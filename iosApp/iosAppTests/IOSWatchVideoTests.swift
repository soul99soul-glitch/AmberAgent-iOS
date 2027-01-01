import XCTest
@preconcurrency import AVFoundation
import WebKit
import SwiftUI
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSWatchVideoTests: XCTestCase {
    private typealias Video = IOSWatchVideo

    func testLocalOnlyKeepsAudioOutOfModelAndPublicLinkOffMac() async throws {
        let model = Model(modelId: "audio", displayName: "audio", id: KotlinUuid.companion.random(),
            type: .chat, customHeaders: [], customBodies: [], inputModalities: [.text, .audio],
            outputModalities: [.text], abilities: [.tool], tools: [], contextWindowTokens: nil, providerOverwrite: nil)
        let audio = UIMessagePart.Audio(url: "data:audio/wav;base64,AAAA", fileName: "test.wav", mime: "audio/wav", metadata: nil)
        let message = IOSChatForegroundFixtures.makeMessage(role: .user, parts: [audio])
        let normal = try await ChatViewModel.prepareOutboundMediaAttachments([message], model: model, provider: nil)
        XCTAssertTrue(normal[0].parts.contains { $0 is UIMessagePart.Audio })
        let projected = try await ChatViewModel.prepareOutboundMediaAttachments([message], model: model,
            provider: nil, localOnly: true)
        XCTAssertFalse(projected[0].parts.contains { $0 is UIMessagePart.Audio })
        XCTAssertTrue(message.parts.contains { $0 is UIMessagePart.Audio })
        let url = try XCTUnwrap(URL(string: "https://youtu.be/example"))
        let result = await Video.link(.init(url: url.absoluteString), url: url, client: nil,
            collabEnabled: true, localOnly: true, prefetch: { _ in nil }) { _ in XCTFail("Unexpected relay") }
        XCTAssertTrue(result.limitations.contains { $0.contains("仅本机") })
    }

    func testProductionCatalogExposesAnalysisIndependentlyOfPlayback() throws {
        let suite = "video-catalog-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults),
                               sharedSettings: IOSSharedSettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        let model = Model(modelId: "test", displayName: "test", id: KotlinUuid.companion.random(),
                          type: .chat, customHeaders: [], customBodies: [], inputModalities: [.text],
                          outputModalities: [.text], abilities: [.tool], tools: [], contextWindowTokens: nil,
                          providerOverwrite: nil)
        let target = VoiceChatTarget(model: model, provider: IOSChatForegroundFixtures.makeProviderSetting())
        let names = vm.makeTextGenerationParams(voiceTarget: target).tools.map(\.name)
        XCTAssertTrue(names.contains("watch_video"))
        XCTAssertTrue(names.contains("media_playback"))
        XCTAssertFalse(vm.makeTextGenerationParams(excludedToolNames: ["watch_video"], voiceTarget: target)
            .tools.contains { $0.name == "watch_video" })
    }

    func testBoardEntrancesAreConnectedOutsideAdvancedAndEmptyStates() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("iosApp")
        func source(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(name + ".swift"), encoding: .utf8)
        }
        let sheet = try source("ChatView").components(separatedBy: ".sheet(isPresented: $shellState.isPresentingDuetTasks").last!
            .components(separatedBy: ".sheet(isPresented:").first!
        for marker in ["onDismiss:", "owner.router.navigate(to: .macTasks)", "onOpenFullTaskBoard:",
                       "shellState.isPresentingDuetTasks = false"] { XCTAssertTrue(sheet.contains(marker), marker) }
        let chrome = try source("Navigation/AmberDuetChrome")
        for marker in ["onOpenFullTaskBoard = card.onOpenFullTaskBoard", "onOpenFullTaskBoard: { actions.onOpenFullTaskBoard() }",
                       "onOpenFullTaskBoard: onOpenFullTaskBoard"] { XCTAssertTrue(chrome.contains(marker), marker) }
        let panel = try source("PersonalInbox/PersonalTasksInboxView").components(separatedBy: "if current.isEmpty").first!
        XCTAssertTrue(panel.contains("Button(action: onOpenFullTaskBoard)"))
        XCTAssertTrue(panel.contains("跨端任务看板"))
        XCTAssertTrue(panel.contains("showsUnread(actor: actor)"))
        let mac = try source("AmberMultiDeviceSettingsView").components(separatedBy: "struct AmberMacSlotSettingsContent").last!
        XCTAssertEqual(mac.components(separatedBy: "打开任务看板").count, 2)
        XCTAssertTrue(mac.components(separatedBy: "if let pending = macStore.pendingPairing").first!.contains("presentingBoardSheet = true"))
        XCTAssertTrue(mac.contains("MacTasksBoardView(store: cloudStore)"))
    }

    func testRenderBoardEntrances() async throws {
        let suite = "video-board-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        func render<V: View>(_ view: V, _ name: String) async throws {
            let host = UIHostingController(rootView: view.environment(RouterPath()).environment(\.locale, Locale(identifier: "zh-Hans")))
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(350))
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        try await render(AmberDuetTaskCenterSheet(gateway: MacGatewayStore(defaults: defaults)), "任务弹窗")
        try await render(AmberMultiDeviceSettingsView(sharedSettings: IOSSharedSettingsStore(userDefaults: defaults),
            conversationStore: IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] }),
            initialTab: .mac), "Mac 设置")
    }

    func testDisabledOrRemovedBiliSiteCannotUseResidualCookie() async throws {
        let suite = "bili-site-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = IOSWebMountRegistry(userDefaults: defaults)
        let web = WKWebsiteDataStore.nonPersistent()
        let store = IOSWebMountCookieStore(dataStore: web)
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "SESSDATA", .value: "fixture",
                                                           .domain: ".bilibili.com", .path: "/"]))
        await web.httpCookieStore.setCookie(cookie)
        let url = URL(string: "https://api.bilibili.com/x/web-interface/view")!
        registry.setEnabled(id: "bilibili", enabled: true)
        let enabled = await store.biliSession(for: url, registry: registry)
        XCTAssertEqual(enabled?.value, cookie.value)
        registry.setEnabled(id: "bilibili", enabled: false)
        let disabled = await store.biliSession(for: url, registry: registry)
        XCTAssertNil(disabled)
        XCTAssertTrue(registry.remove(id: "bilibili"))
        let deleted = await store.biliSession(for: url, registry: registry)
        XCTAssertNil(deleted)
        let remaining = await web.httpCookieStore.allCookies()
        XCTAssertTrue(remaining.contains { $0.name == cookie.name })
    }

    func testCredentialPatternsAreRejectedInBothDirections() throws {
        let url = URL(string: "https://youtu.be/123")!
        for field in ["SESSDATA=abc", "bili_jct=a", "DedeUserID=2", "Cookie: x=2", "Set-Cookie: x=3",
                      "Authorization:  Bearer xyz", "authorization:\tBasic xyz", "access_token%3Dabc",
                      "50% sig%253Dx", "sessionid=x", "session_id=x", "xsec-token=x", "auth%255Fkey%253Dx"] {
            let site = Video.Report(source: "bilibili", executor: "ios_site_only", title: field, transcript_excerpt: field)
            let args = Video.Request().call(url: url, site: site).arguments
            XCTAssertNil(args["prefetched_title"])
            XCTAssertNil(args["prefetched_subtitles"])
            let remote = Video.Report(source: "web", executor: "mac_remote", highlights: [.init(time: "0", text: field)])
            XCTAssertTrue(remote.containsCredentials)
        }
        let natural = "这里讲 cookie 的用法，也聊了 chocolate chip cookies。"
        let site = Video.Report(source: "web", executor: "mac_remote", transcript_excerpt: natural)
        XCTAssertFalse(site.containsCredentials)
        XCTAssertEqual(Video.Request().call(url: url, site: site).arguments["prefetched_subtitles"], .string(natural))
    }

    func testSafeFragmentAndExplicitFrameOptOutStayOnSite() async throws {
        let raw = "https://b23.tv/demo#part%202"
        let url = try XCTUnwrap(PageReading.safeURL(raw))
        XCTAssertEqual(url.absoluteString, raw)
        XCTAssertNil(PageReading.safeURL("https://b23.tv/demo#%2573ig=x"))
        XCTAssertFalse(PageReading.sensitive("Cookie 教程 design=ok 50%"))
        XCTAssertTrue(PageReading.sensitive("50% token%253Dx"))
        let request = Video.Request(url: raw, question: "画面", include_frames: false, focus: "time:1-5")
        XCTAssertFalse(request.needsFrames)
        let report = Video.Report(ok: true, source: "bilibili", executor: "ios_site_only",
                                  transcript_excerpt: "[00:02] 片段", evidence: ["subtitles"])
        let result = await Video.link(request, url: url, client: nil, collabEnabled: true, prefetch: { _ in report },
                                      progress: { _ in XCTFail("不应启动远端读取") })
        XCTAssertTrue(result.ok)
        XCTAssertTrue(result.limitations.isEmpty)
        XCTAssertEqual(request.call(url: url, site: report).arguments["url"], .string(raw))
    }

    func testRemoteCredentialInDecodedNestedStringNeverReachesModel() async {
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: nil, transport: { request, _ in
            let json = #"{"callId":"job","status":"completed","result":{"ok":true,"source":"web","executor":"mac_remote","evidence":["subtitles"],"limitations":["Authorization\u003a Basic private-value"]}}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        do {
            _ = try await Video.remote(client: client, target: "mini", request: .init(tool: Video.rpc), call: Video.Call())
            XCTFail("含凭据的远端结果不应进入对话")
        } catch MacGatewayError.invalidResponse {
        } catch { XCTFail("错误类型不符合预期") }
    }

    func testGenericDeviceCallRejectsVideoBeforeOrchestration() async {
        let result = await IOSRelayToolService.execute(name: IOSRelayToolCatalog.deviceCallToolName,
            arguments: #"{"tool":"video.watch","deviceId":"mini","orchestrationTaskId":"test","plannedSteps":[{}]}"#,
            conversationId: "test", clientProvider: { XCTFail("unexpected dispatch"); return nil },
            cardInserter: { _, _ in XCTFail("unexpected card"); return false })
        XCTAssertTrue(result.contains("use_watch_video"))
    }

    func testSiteOnlySubtitleAndNoCookieOnShortLinkCDNOrRPC() async throws {
        let short = try XCTUnwrap(URL(string: "https://b23.tv/demo"))
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "SESSDATA", .value: "test-only-private-value",
                                                            .domain: ".bilibili.com", .path: "/"]))
        for host in ["bilibili.com", "www.bilibili.com", "api.bilibili.com"] {
            XCTAssertTrue(IOSWebMountCookieStore.matchesBiliSession(cookie, url: URL(string: "https://\(host)/")!))
        }
        for raw in ["https://bilibili.com.fake.org/", "https://b23.tv.fake.org/", "https://evilbilibili.com/"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(Video.source(url), "web")
            XCTAssertFalse(IOSWebMountCookieStore.matchesBiliSession(cookie, url: url))
        }
        XCTAssertFalse(IOSWebMountCookieStore.matchesBiliSession(cookie, url: short))
        XCTAssertFalse(IOSWebMountCookieStore.matchesBiliSession(cookie, url: URL(string: "http://api.bilibili.com/")!))
        XCTAssertTrue(Video.hasCredentials("https://example.com/?%53ESSDATA=abc"))
        let info = await IOSBiliSubtitles.read(short, cookie: cookie) { request in
            let url = try XCTUnwrap(request.url)
            let auth = request.value(forHTTPHeaderField: "Cookie")
            XCTAssertEqual(auth != nil, url.host == "api.bilibili.com")
            var headers = [String: String]()
            let json: String
            switch url.path {
            case "/demo":
                headers["Location"] = "https://www.bilibili.com/video/BV1234567890?p=2"
                json = ""
            case "/x/web-interface/view":
                json = #"{"data":{"title":"讲解","bvid":"BV1234567890","cid":1,"pages":[{"page":2,"cid":42,"duration":65}]}}"#
            case "/x/web-interface/nav":
                json = #"{"data":{"isLogin":true,"wbi_img":{"img_url":"https://i.example.com/0123456789abcdef0123456789abcdef.png","sub_url":"https://i.example.com/0123456789abcdef0123456789abcdef.png"}}}"#
            case "/x/player/wbi/v2":
                XCTAssertTrue(url.query?.contains("cid=42") == true)
                XCTAssertTrue(url.query?.contains("w_rid=") == true)
                json = #"{"data":{"subtitle":{"subtitles":[{"lan":"zh","subtitle_url":"  "},{"lan":"en","subtitle_url":"//aisubtitle.hdslb.com/en"},{"lan":"ai-zh","subtitle_url":"//aisubtitle.HDSLB.COM/zh"}]}}}"#
            case "/zh": json = #"{"body":[{"from":1,"content":"   "},{"from":61.2,"content":"结论"}]}"#
            default: throw URLError(.badURL)
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: headers.isEmpty ? 200 : 302,
                                                    httpVersion: nil, headerFields: headers)!)
        }
        let report = try XCTUnwrap(info)
        XCTAssertEqual(report.transcript_excerpt, "[01:01] 结论")
        XCTAssertEqual(report.duration_seconds, 65)
        XCTAssertFalse(report.json().contains(cookie.value))
        let fast = await Video.link(.init(url: short.absoluteString), url: short, client: nil, collabEnabled: true,
                                    prefetch: { _ in report }, progress: { _ in XCTFail() })
        XCTAssertTrue(fast.ok && fast.limitations.isEmpty)
        let request = Video.Request(question: "PPT 写了什么？").call(url: short, site: report)
        XCTAssertEqual(request.arguments["include_frames"], .bool(true))
        XCTAssertEqual(request.arguments["prefetched_title"], .string("讲解"))
        XCTAssertEqual(request.arguments["prefetched_subtitles"], .string("[01:01] 结论"))
        let wire = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        XCTAssertFalse(wire.contains(cookie.value) || wire.contains("SESSDATA") || wire.contains("Cookie"))
    }

    func testRedirectOutsideSiteAndEscapedSessionEchoAreRejected() async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "SESSDATA", .value: "secret-value",
                                                            .domain: ".bilibili.com", .path: "/"]))
        let short = URL(string: "https://b23.tv/short")!
        let rejected = await IOSBiliSubtitles.read(short, cookie: cookie) { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (Data(), HTTPURLResponse(url: short, statusCode: 302, httpVersion: nil,
                headerFields: ["Location": "https://bilibili.com.invalid/video/BV1234567890"])!)
        }
        XCTAssertNil(rejected)
        let url = URL(string: "https://www.bilibili.com/video/BV1234567890")!
        let echoed = await IOSBiliSubtitles.read(url, cookie: cookie) { request in
            let data = Data(#"{"data":{"title":"secret\u002dvalue","bvid":"BV1234567890","cid":42}}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertNil(echoed)
    }

    func testRemotePollUsesOnlyVideoCallAndDoesNotRegisterWriteback() async throws {
        let url = URL(string: "https://youtu.be/123")!
        let probe = WatchVideoProbe()
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: nil,
                                      transport: { request, _ in try await probe.respond(request) })
        var stages = [Video.Stage]()
        let result = await Video.link(.init(url: url.absoluteString, focus_start_sec: 2), url: url,
                                      client: client, collabEnabled: true, prefetch: { _ in XCTFail(); return nil },
                                      progress: { stages.append($0) })
        XCTAssertEqual(stages, [.computer])
        XCTAssertEqual(result.executor, "mac_remote")
        XCTAssertEqual(result.visual_notes, "画面")
        let paths = await probe.paths
        XCTAssertEqual(paths, ["/v2/devices/capabilities", "/v2/devices/mini/calls", "/v2/devices/calls/job"])
        XCTAssertFalse(MacGatewayStore.shouldRegisterPendingCallWriteback(tool: Video.rpc, orchestration: nil))
        do {
            let call = Video.Call(timeout: .milliseconds(50))
            _ = try await call.perform {
                try await Video.remote(client: client, target: "mini",
                    request: .init(tool: Video.rpc, arguments: ["include_frames": .bool(true)], waitSeconds: 25),
                    call: call)
            }
            XCTFail("pending 必须有截止时间")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
    }

    func testTotalTimeoutDuringDiscoveryKeepsSiteSubtitlesAndDoesNotDispatch() async throws {
        let url = URL(string: "https://www.bilibili.com/video/BV1234567890")!
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: nil,
            transport: { request, _ in
                XCTAssertEqual(request.url?.path, "/v2/devices/capabilities")
                try await Task.sleep(for: .seconds(2))
                XCTFail("查询设备也必须计入总时限")
                throw URLError(.timedOut)
            })
        let call = Video.Call(timeout: .milliseconds(100))
        let report = try await call.perform {
            await Video.link(.init(url: url.absoluteString, include_frames: true), url: url, client: client,
                             collabEnabled: true, call: call, prefetch: { _ in
                .init(ok: true, source: "bilibili", executor: "ios_site_only",
                      transcript_excerpt: "已有字幕", evidence: ["subtitles"])
            }, progress: { _ in XCTFail("不应派单") })
        }
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.transcript_excerpt, "已有字幕")
        XCTAssertTrue(report.limitations.contains { $0.contains("超时") && $0.contains("未查看画面") })
    }

    func testVideoTransferKeepsOriginalPollAndDeadline() async throws {
        let suite = "video-transfer-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let probe = WatchVideoProbe()
        let gateway = MacGatewayStore(defaults: defaults)
        gateway.client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: nil,
                                          transport: { request, _ in try await probe.respond(request) })
        let harness = IOSChatForegroundHarness(toolNames: [])
        let tool = UIMessagePart.Tool(toolCallId: "watch", toolName: Video.name,
            input: #"{"url":"https://youtu.be/123","include_frames":true}"#, output: [],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        let provider = IOSChatKernelRunHostTestCase.HostScriptedProvider(rounds: [
            .init(message: IOSChatForegroundFixtures.assistantMessage(parts: [tool]), finishReason: "stop")
        ])
        let host = ChatKernelRunHost(dependencies: harness.dependencies, bindings: harness.bindings,
                                     backgroundExecution: harness.keepAlive, toolLedger: harness.ledger, textProvider: provider)
        let runtime = host.toolRuntimeForTesting
        runtime.videoGateway = gateway
        var transferred: IOSChatBackgroundHandoff?
        host.backgroundStartOverrideForTesting = { handoff, _ in transferred = handoff; return true }
        host.start(providerSetting: harness.providerSetting,
                   params: IOSChatForegroundFixtures.makeParams(toolNames: [], tools: [Video.declaration]),
                   inputDigest: suite, conversationId: harness.conversationId, uploadMessages: harness.messages, runId: suite)
        defer { if host.isRunning { host.cancel() } }
        for _ in 0..<300 where runtime.videoCalls[suite]?.pending == nil { try await Task.sleep(for: .milliseconds(10)) }
        let call = try XCTUnwrap(runtime.videoCalls[suite])
        let sentConversation = await probe.conversation
        XCTAssertEqual(sentConversation, harness.conversationId.toHexDashString())
        XCTAssertEqual(call.pending?.callId, "job")
        let deadline = call.deadline
        XCTAssertTrue(host.handoffCurrentGenerationToBackground(conversationStore: IOSConversationStore(baseDirectory: directory)))
        let snapshot = try XCTUnwrap(transferred)
        XCTAssertNotNil(IOSChatForegroundFixtures.toolPart(toolCallId: "watch", in: snapshot.uploadMessages))
        XCTAssertEqual(runtime.videoCalls[suite]?.deadline, deadline)
        let completion = try XCTUnwrap(call.handoff)
        await completion.value
        XCTAssertNil(runtime.videoCalls[suite])
        XCTAssertTrue(harness.log.snapshot().contains(.toolCallFinished(tool: Video.name, outcome: "completed")))
        XCTAssertNil(harness.log.terminalStatus())
        XCTAssertEqual(provider.callCount, 1)
        let paths = await probe.paths
        XCTAssertEqual(paths, ["/v2/devices/capabilities", "/v2/devices/mini/calls", "/v2/devices/calls/job"])
    }

    func testCancelReceiptMustMatchOriginalCallAndTreats409AsAlreadyFinished() async throws {
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: "test-origin",
            transport: { request, _ in
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-origin")
                let status: Int
                switch url.path {
                case "/v2/devices/calls/job/cancel", "/v2/devices/calls/other/cancel": status = 200
                case "/v2/devices/calls/finished/cancel": status = 409
                case "/v2/devices/calls/denied/cancel": status = 403
                default: throw URLError(.badURL)
                }
                let data = status == 200 ? WatchVideoProbe.cancelled : Data()
                return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
        for _ in 0..<2 {
            let accepted = try await client.cancelVideoCall(callId: "job")
            XCTAssertTrue(accepted)
        }
        let finished = try await client.cancelVideoCall(callId: "finished")
        XCTAssertFalse(finished)
        do {
            try await client.cancelVideoCall(callId: "other")
            XCTFail("不能认领其他调用的取消回执")
        } catch MacGatewayError.invalidResponse {}
        do {
            try await client.cancelVideoCall(callId: "denied")
            XCTFail("不能把无权取消视为已完成")
        } catch MacGatewayError.forbidden {}
    }

    func testCancelledPollReportsStoppedWithoutAnotherCancel() async throws {
        let probe = WatchVideoProbe(cancelledOnPoll: true)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: nil,
                                      transport: { request, _ in try await probe.respond(request) })
        let url = URL(string: "https://youtu.be/123")!
        let call = Video.Call()
        let result = await Video.link(.init(url: url.absoluteString, include_frames: true), url: url,
            client: client, collabEnabled: true, call: call, prefetch: { _ in XCTFail(); return nil }, progress: { _ in })
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.limitations, ["已停止查看视频。"])
        XCTAssertNil(call.pending)
        let paths = await probe.paths
        XCTAssertEqual(paths, ["/v2/devices/capabilities", "/v2/devices/mini/calls", "/v2/devices/calls/job"])
    }

    func testVideoExplicitCancelReleasesOnce() async throws {
        let probe = WatchVideoProbe()
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: nil,
                                      transport: { request, _ in try await probe.respond(request) })
        let call = Video.Call()
        let task = Task {
            try await call.perform {
                try await Video.remote(client: client, target: "mini",
                    request: .init(tool: Video.rpc, arguments: ["include_frames": .bool(true)], waitSeconds: 25),
                    call: call)
            }
        }
        for _ in 0..<100 where call.pending == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(call.pending?.callId, "job")
        call.cancel()
        call.cancel()
        do { _ = try await task.value; XCTFail("已取消") } catch is CancellationError {}
        for _ in 0..<100 {
            if await probe.paths.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let paths = await probe.paths
        XCTAssertEqual(paths, ["/v2/devices/mini/calls", "/v2/devices/calls/job/cancel"])
    }

    func testNoComputerAndByteBudgets() async throws {
        let url = URL(string: "https://www.bilibili.com/video/BV1234567890")!
        let result = await Video.link(.init(url: url.absoluteString), url: url, client: nil, collabEnabled: true,
                                      prefetch: { _ in .init(source: "bilibili", executor: "ios_site_only", title: "只有标题") },
                                      progress: { _ in XCTFail() })
        XCTAssertFalse(result.ok)
        XCTAssertFalse(result.limitations.isEmpty)
        var site = result
        site.transcript_excerpt = String(repeating: "中文🐱\n\"", count: 20000)
        let call = Video.Request().call(url: url, site: site)
        let text = try XCTUnwrap(call.arguments["prefetched_subtitles"]?.stringValue)
        XCTAssertLessThanOrEqual(text.utf8.count, 24 * 1024)
        XCTAssertFalse(text.contains("�"))
        XCTAssertLessThanOrEqual(site.json().utf8.count, 10 * 1024)
        XCTAssertLessThanOrEqual(site.json(focused: true).utf8.count, 48 * 1024)
        XCTAssertNoThrow(try JSONDecoder().decode(Video.Report.self, from: Data(site.json().utf8)))
        for stage in Video.Stage.allCases {
            XCTAssertEqual(ChatToolStepModel.activeProgressTitle(toolName: Video.name, input: stage.rawValue), stage.rawValue)
        }
    }
}

private actor WatchVideoProbe {
    static let cancelled = Data(#"{"callId":"job","status":"failed","error":{"code":"call_cancelled"}}"#.utf8)
    private let cancelledOnPoll: Bool
    init(cancelledOnPoll: Bool = false) { self.cancelledOnPoll = cancelledOnPoll }
    private(set) var paths = [String]()
    private(set) var conversation: String?
    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        paths.append(url.path)
        let data: Data
        switch url.path {
        case "/v2/devices/capabilities":
            func device(_ name: String, live: Bool = true, consent: Bool = true, tools: [String] = ["video.watch"]) -> IOSPairedDeviceCapabilitiesSnapshot {
                .init(deviceId: name, deviceName: name == "mini" ? "Mac mini" : name, platform: "macos",
                      protocol: "1", appVersion: "1", tools: tools, consent: ["macRunTask": consent], live: live, updatedAtMs: 1)
            }
            data = try JSONEncoder().encode([device("常驻1", live: false), device("常驻2", consent: false),
                                             device("常驻3", tools: []), device("MacBook"), device("mini")])
        case "/v2/devices/mini/calls":
            XCTAssertEqual(request.timeoutInterval, 30)
            let call = try JSONDecoder().decode(CrossDeviceCallRequest.self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(call.tool, "video.watch")
            XCTAssertEqual(call.waitSeconds, 25)
            XCTAssertEqual(call.arguments["include_frames"], .bool(true))
            conversation = call.conversationId
            data = Data(#"{"callId":"job","status":"pending"}"#.utf8)
        case "/v2/devices/calls/job/cancel":
            XCTAssertEqual(request.httpMethod, "POST")
            data = Self.cancelled
        case "/v2/devices/calls/job":
            XCTAssertEqual(request.httpMethod, "GET")
            data = cancelledOnPoll ? Self.cancelled : Data(#"{"callId":"job","status":"completed","result":{"ok":true,"source":"youtube","executor":"mac_remote","visual_notes":"画面","evidence":["frames"],"limitations":[]}}"#.utf8)
        default: throw URLError(.badURL)
        }
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

extension IOSWatchVideoTests {
    func testHandleRequiresBothCapabilitiesAndMatchingOriginWithOneRollback() async throws {
        let ref = UUID().uuidString
        let url = URL(string: "https://example.org/v?p=2")!
        let probe = ReadingProbe(ref: ref)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "", token: nil,
                                      transport: { request, _ in try await probe.respond(request) })
        func read(_ owner: String, _ handle: String?) async -> Video.Report {
            await Video.link(.init(url: url.absoluteString, focus: "time:120-180", source_ref: handle),
                             url: url, client: client, collabEnabled: true, conversationId: owner,
                             prefetch: { _ in nil }, progress: { _ in })
        }
        let first = await read("home", ref)
        XCTAssertEqual(first.source_ref, ref)
        XCTAssertEqual(first.excerpt, "[02:05] 结论")
        XCTAssertEqual(first.outline?.first?.anchor, "time:1-61")
        let alternate = await read("other", ref)
        XCTAssertNil(alternate.source_ref)
        let rollback = await read("home", ref)
        XCTAssertNil(rollback.source_ref)
        XCTAssertEqual(rollback.excerpt, "[02:05] 结论")
        let requests = await probe.requests
        XCTAssertEqual(requests.map(\.conversationId), ["home", "other", "home", "home"])
        XCTAssertEqual(requests.map { $0.arguments["source_ref"]?.stringValue }, [nil, nil, ref, nil])
        for wire in requests {
            XCTAssertNil(wire.arguments["focus"])
            XCTAssertEqual(wire.arguments["focus_start_sec"], .int(120))
            XCTAssertEqual(wire.arguments["focus_end_sec"], .int(180))
        }
    }

    func testNoResubmitOnAmbiguousTransportAndNoHandleOnLegacyCloud() async throws {
        let probe = ReadingProbe(ref: UUID().uuidString, fail: true)
        let client = MacGatewayClient(addrs: ["one.invalid", "two.invalid"], port: 443, fingerprint: "", token: nil,
            transport: { request, _ in try await probe.respond(request) })
        do {
            _ = try await Video.remote(client: client, target: "mac", request: .init(tool: Video.rpc),
                                       call: Video.Call())
            XCTFail("传输中断")
        } catch {}
        let requests = await probe.requests
        XCTAssertEqual(requests.count, 1)
        let plain = CrossDeviceCallResponse(callId: "x", status: "pending")
        let data = try JSONEncoder().encode(plain)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("originToolOnly"))
        XCTAssertNil(try JSONDecoder().decode(CrossDeviceCallResponse.self, from: data).originToolOnly)
    }

    func testBiliQuestionSelectsTailAndTimeFocusExcludesOpening() async throws {
        let url = URL(string: "https://b23.tv/demo")!
        let text = String(repeating: "[00:01] 开场中文⚡️\"\\\n", count: 2000) + "[02:05] 通关口令红色\n[03:00] 结尾"
        let info = Video.Report(ok: true, source: "bilibili", executor: "ios_site_only", transcript_excerpt: text, evidence: ["subtitles"])
        let first = await Video.link(.init(url: url.absoluteString, question: "通关口令是什么？"), url: url,
                                     client: nil, collabEnabled: true, prefetch: { _ in info }, progress: { _ in })
        XCTAssertTrue(first.json().contains("红色"))
        XCTAssertLessThanOrEqual(first.json().utf8.count, 10240)
        let focused = await Video.link(.init(focus: "time:120-180"), url: url, client: nil,
                                       collabEnabled: true, prefetch: { _ in info }, progress: { _ in })
        XCTAssertEqual(focused.transcript_excerpt, "[02:05] 通关口令红色")
        XCTAssertEqual(Video.Request(focus_end_sec: 30, focus: "time:1-2").selection, .invalid)
    }

    func testInlineASRChunksWAVAt150SecondsAndRestoresOffsets() async throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            for second in 0..<180 {
                buffer.floatChannelData?[0].update(repeating: second < 150 ? 0 : 0.5, count: 16000)
                try file.write(from: buffer)
            }
        }
        let media = try await OutboundMedia.inspectVideo(source: url.absoluteString, mime: "audio/wav",
            start: nil, end: nil, frames: false, audio: true)
        let wav = try XCTUnwrap(media.wav)
        for source in [VideoASR.Source.dashscope, .gemini] {
            let client = VideoASR.Client(source: source, url: url, headers: [:], model: "fixture")
            let text = try await Video.transcribeWAV(wav, source: source, offset: 60) { chunk, start in
                let length = (start == 60 ? 150 : 30) * 32_000
                XCTAssertEqual(chunk.count, length + 44)
                let riffSize = chunk.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
                let dataSize = chunk.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self) }
                XCTAssertEqual(riffSize.littleEndian, UInt32(length + 36))
                XCTAssertEqual(dataSize.littleEndian, UInt32(length))
                let expected = start == 60 ? wav.dropFirst(44).prefix(length) : wav.suffix(length)
                XCTAssertEqual(chunk.dropFirst(44), expected)
                let body = try XCTUnwrap(client.request(chunk).httpBody)
                XCTAssertLessThan(body.count, 10_000_000)
                let response = source == .dashscope
                    ? #"{"sentences":[{"begin_time":1000,"text":"语音"}]}"#
                    : #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"语音"}]}}]}"#
                return try client.transcript(Data(response.utf8), offset: start)
            }
            XCTAssertEqual(text, source == .dashscope ? "[01:01] 语音\n[03:31] 语音" : "[01:00] 语音\n[03:30] 语音")
        }
        let whole = try await Video.transcribeWAV(wav, source: .whisper, offset: 0) { audio, _ in
            XCTAssertEqual(audio, wav)
            return "完整"
        }
        XCTAssertEqual(whole, "完整")
    }

    func testWavUsesOnlySelectedSecondOfLongAudio() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            for index in 0..<181 {
                buffer.floatChannelData?[0].update(repeating: index == 120 ? 0 : 0.5, count: 16000)
                try file.write(from: buffer)
            }
        }
        let full = try await OutboundMedia.inspectVideo(source: url.absoluteString, mime: "audio/wav", start: nil,
                                                        end: nil, frames: false, audio: true)
        XCTAssertNil(full.wav)
        let selected = try await OutboundMedia.inspectVideo(source: url.absoluteString, mime: "audio/wav", start: 120,
                                                            end: 121, frames: false, audio: true)
        let wav = try XCTUnwrap(selected.wav)
        XCTAssertEqual(wav.count, 32044)
        XCTAssertTrue(wav.dropFirst(44).allSatisfy { $0 == 0 })
    }
}

private actor ReadingProbe {
    let ref: String
    let fail: Bool
    var requests = [CrossDeviceCallRequest]()
    init(ref: String, fail: Bool = false) { self.ref = ref; self.fail = fail }

    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        if request.httpMethod == "GET" {
            let mac = IOSPairedDeviceCapabilitiesSnapshot(deviceId: "mac", deviceName: "Mac", platform: "macos",
                protocol: "1", appVersion: "1", tools: ["video.watch"], consent: ["macRunTask": true], live: true, updatedAtMs: 1)
            return (try JSONEncoder().encode([mac]), response)
        }
        requests.append(try JSONDecoder().decode(CrossDeviceCallRequest.self, from: XCTUnwrap(request.httpBody)))
        if fail { throw URLError(.networkConnectionLost) }
        if requests.count == 3 {
            return (Data(#"{"callId":"","status":"failed","error":{"code":"invalid_args"}}"#.utf8), response)
        }
        let result = VideoReading.Report(ok: true, source: "web", executor: "mac_remote",
            transcript_excerpt: "[00:01] 开场\n[02:05] 结论", evidence: ["subtitles"], source_ref: ref)
        let value = try JSONDecoder().decode(CrossDeviceJSONValue.self, from: JSONEncoder().encode(result))
        let reply = CrossDeviceCallResponse(callId: "job", status: "completed", result: value,
                                            originToolOnly: requests.count == 1 ? true : nil)
        return (try JSONEncoder().encode(reply), response)
    }
}
