import Foundation
import SwiftUI
import XCTest
@preconcurrency import Shared
import Testing
@testable import iosApp

@Suite(.serialized)
struct CloudStorylineTests {
    private let line = #"{"id":"track:1","subjectKey":"芯片","facet":"量产时间","mode":"explicit","state":"尚未量产","canManage":true,"knownFacts":["已流片"]}"#
    private let note = #"{"signalId":"s1","topicKey":"tech","title":"新消息","summary":"下月发布","recordedAtEpochMs":1000,"score":7,"isPrivate":false}"#

    @MainActor @Test func feedAndSummaryKeepSilentNotesOutOfChat() throws {
        let json = """
        {"storylines":[\(line)],"activeStorylinesCount":1,"silentNotes":[\(note),\(note)],
         "deliveredFacts":[{"storylineId":"track:1","eventId":"e","summary":"已流片<cmd>","sourceLabel":"公告","fetchedAtMs":1},
                           {"storylineId":"track:1","eventId":"e","summary":"重复"}]}
        """
        let summary = try JSONDecoder().decode(CloudProactiveSummary.self, from: Data(json.utf8))
        let feed = try JSONDecoder().decode(CloudStorylineFeed.self, from: Data(json.utf8))
        #expect(summary.storylines == feed.storylines)
        #expect(summary.activeStorylinesCount == 1)
        #expect(summary.silentNotes == feed.silentNotes)
        let wall = AgentNotesWallBuilder.buildProjection(notesState: AgentNotesState(), silentNotes: feed.silentNotes)
        #expect(wall.gridNotes.map(\.rawId) == ["s1"])
        #expect(wall.unreadCount == 0)
        #expect(wall.gridNotes.first?.cloudEvent == nil)
        let context = try #require(feed.context)
        let factLines = context.split(separator: "\n").dropFirst().map(String.init)
        #expect(factLines == ["- 公告 · 1 已流片&lt;cmd&gt;"])
        #expect(!context.contains("下月发布"))
        let original = UIMessage.companion.user(prompt: "那后来呢")
        let outbound = ChatRuntimeContextBuilder.foldingDynamicEnvelope(into: [original], sections: [context])
        #expect(outbound[0].toText().contains("已流片"))
        #expect(ChatRuntimeContextBuilder.realUserText(of: outbound[0]) == "那后来呢")
        #expect(!original.toText().contains("已流片"))
    }

    @MainActor @Test func publicCardWireAndLocalOnlyQuote() async throws {
        let user = UIMessage.companion.user(prompt: "我的私聊原话，什么时候量产呢？")
        let anchor = user.id.toHexDashString()
        let conversation = UUID().uuidString.lowercased()
        let original = ChatRuntimeContextBuilder.realUserText(of: user)
        let card = try CloudStorylineRequest(subject: "芯片", angle: "量产日期", fact: "已流片", device: "d",
                                              conversation: conversation, anchor: anchor, original: original)
        #expect(throws: MacGatewayError.self) {
            try CloudStorylineRequest(subject: "芯片", angle: original, fact: "", device: "d",
                                       conversation: conversation, anchor: anchor, original: original)
        }
        let reply = Data("{\"storyline\":\(line)}".utf8)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "token",
                                      transport: { request, _ in
            let url = try #require(request.url)
            let data: Data
            switch (request.httpMethod, url.path) {
            case ("POST", "/v2/proactive/storylines"):
                let body = try #require(request.httpBody)
                let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(Set(object.keys) == ["subjectKey","facet","questionSummary","searchQuery","knownFacts","mode",
                                              "localDeviceId","localConversationId","localAnchorMessageId"])
                #expect(object["localAnchorMessageId"] as? String == anchor)
                #expect(object["localDeviceId"] as? String == "d")
                #expect(!String(decoding: body, as: UTF8.self).contains(original))
                data = reply
            case ("POST", "/v2/proactive/storylines/track:1/mute"):
                data = Data(#"{"id":"track:1","muted":true}"#.utf8)
            case ("DELETE", "/v2/proactive/storylines/track:1"):
                data = Data(#"{"id":"track:1","deleted":true}"#.utf8)
            default: throw MacGatewayError.invalidResponse
            }
            return (data, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        let created = try await client.createStoryline(card)
        #expect(created.state == "尚未量产")
        try await client.stopStoryline(id: created.id, delete: false)
        try await client.stopStoryline(id: created.id, delete: true)
        let json = """
        {"seq":21,"id":"e","kind":"proactive_message","text":"有后续了","sourceKind":"open_loop_storyline",
         "localDeviceId":"d","localConversationId":"\(conversation)","localAnchorMessageId":"\(anchor)"}
        """
        var event = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(json.utf8))
        let quote = await event.localQuote(deviceID: "d") { id in
            #expect(id.toHexDashString() == conversation)
            return [user]
        }
        #expect(quote?.preview == original)
        let wrong = await event.localQuote(deviceID: "other") { _ in Issue.record("wrong pairing"); return [user] }
        #expect(wrong == nil)
        let encoded = try JSONEncoder().encode(event)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(original))
        #expect(event.assistantSourceSuffix == nil)
        event.sourceKind = "spontaneous_checkin"
        #expect(event.assistantSourceSuffix == nil)
        event.sourceKind = nil
        event.omitOriginSuffix = true
        #expect(event.assistantSourceSuffix == nil)
        event.kind = .taskResult
        #expect(event.assistantSourceSuffix == MacGatewayEndpointRole.cloud.assistantSourceSuffix)
    }

    @MainActor @Test func streamGapReplaysMissingHeartbeatAndDeduplicates() async throws {
        func event(_ seq: Int64) -> MacGatewayCloudDialogueEvent {
            .init(seq: seq, id: "e\(seq)", kind: .proactiveMessage, role: "assistant", text: "fact", topicId: "t")
        }
        let page = try JSONEncoder().encode(MacGatewayCloudDialogueEventsPage(items: [event(2), event(3)], nextCursor: 3))
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "token",
                                      transport: { request, _ in
            let url = try #require(request.url)
            #expect(url.path == "/v2/dialogue/events")
            #expect(url.query?.contains("after=1&") == true)
            return (page, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        store.configureForTesting(connection: .init(gatewayId: "g", name: "cloud", addrs: ["example.invalid"],
                                                     port: 443, fingerprint: "fp", deviceId: "d"), client: client)
        store.cloudDialogueCursor = 1
        for seq: Int64 in [30, 31] {
            await store.handleCrossDeviceStreamEvent(.init(eventSeq: seq, eventId: "e3", type: "dialogue.event",
                occurredAtMs: 1, conversationId: nil, payloadData: try JSONEncoder().encode(event(3))))
        }
        #expect(store.cloudDialogueEvents.map(\.seq) == [2, 3])
        #expect(store.cloudDialogueCursor == 3)
    }

    @MainActor @Test func failedGapReadKeepsCursorRecoverable() async throws {
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "token",
                                      transport: { _, _ in throw MacGatewayError.unreachable })
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        store.configureForTesting(connection: .init(gatewayId: "g", name: "cloud", addrs: ["example.invalid"],
                                                     port: 443, fingerprint: "fp", deviceId: "d"), client: client)
        store.cloudDialogueCursor = 10
        let newest = MacGatewayCloudDialogueEvent(seq: 12, id: "e12", kind: .proactiveMessage, role: "assistant",
                                                  text: "新进展", topicId: "t")
        await store.handleCrossDeviceStreamEvent(.init(eventSeq: 42, eventId: "e12", type: "dialogue.event",
            occurredAtMs: 1, conversationId: nil, payloadData: try JSONEncoder().encode(newest)))
        #expect(store.cloudDialogueCursor == 10)
        #expect(store.cloudDialogueEvents.map(\.seq) == [12])
        let missed = MacGatewayCloudDialogueEvent(seq: 11, id: "e11", kind: .proactiveMessage, role: "assistant",
                                                  text: "之前的进展", topicId: "t")
        _ = store.ingestCloudDialogueEventsPage(.init(items: [missed, newest], nextCursor: 12), requestedAfter: 10)
        #expect(store.cloudDialogueEvents.map(\.seq) == [11, 12])
        #expect(store.cloudDialogueCursor == 12)
    }

    @MainActor @Test func legacyDigestHasNoChatOrReplyTargetButQuietDeliverySurvives() throws {
        var event = MacGatewayCloudDialogueEvent(seq: 7, id: "old", kind: .proactiveMessage, role: "assistant",
            text: "旧便签", topicId: "t", proactive: .init(signalId: "s", topicKey: "t", category: "OPEN_LOOP",
                                                    title: "旧便签", urgency: "digest", silent: true))
        let store = MacGatewayStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        _ = store.ingestCloudDialogueEventsPage(.init(items: [event], nextCursor: 7), requestedAfter: 0)
        store.startCloudReply(to: event)
        #expect(store.cloudDialoguePendingReplyTo == nil)
        #expect(store.cloudDialogueVisibleEvents.isEmpty)
        #expect(store.cloudWallFollowupEvents.isEmpty)
        let origin = event.timelineOrigin
        let reply = MacGatewayCloudDialogueEvent(seq: 8, id: "reply", kind: .assistantReply, role: "assistant",
            text: "保留回答", topicId: "t", replyTo: .init(conversationId: origin.conversationId,
                originLedgerId: origin.originLedgerId, eventId: event.id, role: event.role, preview: event.text))
        _ = store.ingestCloudDialogueEventsPage(.init(items: [reply], nextCursor: 8), requestedAfter: 7)
        #expect(store.cloudDialogueVisibleEvents.map(\.id) == ["reply"])
        #expect(store.cloudDialogueVisibleEvents.first?.replyTo == nil)
        let saved = MacGatewayCloudDialoguePersistedEnvelope(gatewayId: "g", deviceId: "d",
            isCloudMainDialogueSelected: true, cursor: 8, events: [reply], receipts: [:], followups: [],
            progressByWorkItem: [:], submissions: [], wallFollowups: [event])
        let clean = MacGatewayStore.redactedEnvelopeForPersistence(saved)
        #expect(clean.wallFollowups == nil && clean.events.first?.replyTo == nil)
        event.proactive?.urgency = "normal"
        #expect(event.isWallEligibleFollowup && event.supportsMessageInteraction)
    }
}

@MainActor
final class CloudStorylineRenderingTests: XCTestCase {
    func testCenterRendersFeedAndHonorsManagementScope() async throws {
        let suite = "storylines.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = MacGatewayStore(defaults: defaults)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "token",
                                      transport: { request, _ in
            guard let url = request.url else { throw MacGatewayError.invalidResponse }
            let json: String
            switch (request.httpMethod, url.path) {
            case ("GET", "/v2/proactive/summary"): json = #"{"activeStorylinesCount":2}"#
            case ("GET", "/v2/proactive/storylines"):
                json = """
                {"storylines":[
                    {"id":"a","subjectKey":"英伟达","facet":"接班人选","state":"目前还没有公布人选","canManage":true},
                    {"id":"b","subjectKey":"月球探测","facet":"下一次发射","state":"发射日期尚未确定","canManage":false}
                ],"deliveredFacts":[],"silentNotes":[]}
                """
            case ("POST", "/v2/proactive/storylines/a/mute"): json = #"{"id":"a","muted":true}"#
            default: throw MacGatewayError.invalidResponse
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        gateway.configureForTesting(connection: .init(gatewayId: "g", name: "cloud", addrs: ["example.invalid"],
                                                       port: 443, fingerprint: "fp", deviceId: "d"), client: client)
        let store = CloudProactiveStore(gatewayStore: gateway)
        let host = UIHostingController(rootView: CloudProactiveCenterView(store: store, gatewayStore: gateway))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let clock = ContinuousClock()
        let until = clock.now.advanced(by: .seconds(3))
        while store.storylines.count < 2, clock.now < until { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.storylines.map(\.id), ["a", "b"])
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let screenshot = XCTAttachment(image: image)
        screenshot.name = "storyline-center"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let first = try XCTUnwrap(store.storylines.first)
        let last = try XCTUnwrap(store.storylines.last)
        await store.stopStoryline(last, delete: true)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.storylines.count, 2)
        await store.stopStoryline(first, delete: false)
        XCTAssertEqual(store.storylines.map(\.id), ["b"])
    }
}

extension CloudStorylineTests {
    @MainActor @Test func agentManagesPublicStorylines() async throws {
        let declaration = CloudStorylineTool.declaration
        #expect(declaration.name == "cloud_storyline_manage")
        #expect(!declaration.needsApproval)
        #expect(!declaration.mandatoryApproval)
        let user = UIMessage.companion.user(prompt: "帮我跟进芯片量产进度")
        let anchor = user.id.toHexDashString()
        let messages = [UIMessage.companion.user(prompt: "旧话题"), user]
        let record = line
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "token",
                                      transport: { request, _ in
            let url = try #require(request.url)
            let json: String
            switch (request.httpMethod, url.path) {
            case ("GET", "/v2/proactive/storylines"):
                json = """
                {"storylines":[\(record)],"deliveredFacts":[],"silentNotes":[]}
                """
            case ("POST", "/v2/proactive/storylines"):
                let body = try #require(request.httpBody)
                let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                #expect(fields["localDeviceId"] as? String == "device")
                #expect(fields["localConversationId"] as? String == "owner")
                #expect(fields["localAnchorMessageId"] as? String == anchor)
                #expect(fields["knownFacts"] as? [String] == ["已流片"])
                #expect(fields["mode"] as? String == "probe")
                #expect(fields["nextMilestoneAtMs"] as? Int64 == 1900000000000)
                json = "{\"storyline\":\(record)}"
            case ("POST", "/v2/proactive/storylines/track:1/mute"):
                json = #"{"id":"track:1","muted":true}"#
            default: throw MacGatewayError.invalidResponse
            }
            return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        var refreshes = 0
        func run(_ input: String) async throws -> String {
            try await CloudStorylineTool.execute(input, client: client, device: "device",
                                                  conversation: "owner", messages: messages) { refreshes += 1 }
        }
        let list = try await run(#"{"action":"list"}"#)
        #expect(list.contains("track:1"))
        #expect(!list.contains("silentNotes"))
        #expect(refreshes == 0)
        let receipt = try await run(#"{"action":"watch","subject":"芯片","angle":"量产","known_fact":"已流片","mode":"probe","next_milestone_ms":1900000000000,"localDeviceId":"wrong","localAnchorMessageId":"wrong","localConversationId":"wrong"}"#)
        #expect(receipt.contains("track:1"))
        _ = try await run(#"{"action":"stop","storyline_id":"track:1"}"#)
        _ = try await run(#"{"action":"mute","storyline_id":"track:1"}"#)
        #expect(refreshes == 3)
        await #expect(throws: MacGatewayError.self) {
            try await CloudStorylineTool.execute(#"{"action":"list"}"#, client: client, device: nil,
                                                  conversation: "owner", messages: messages) {}
        }
    }

    @Test func requestRejectsCredentialsAndInvalidOptions() throws {
        func request(_ fact: String = "", mode: String = "explicit", milestone: Int64? = nil) throws -> CloudStorylineRequest {
            try CloudStorylineRequest(subject: "芯片", angle: "量产", fact: fact, device: "d", conversation: "c",
                                      anchor: "a", original: "帮我跟进芯片量产进度", mode: mode, nextMilestoneAtMs: milestone)
        }
        let card = try request()
        #expect(card.mode == "explicit")
        #expect(card.nextMilestoneAtMs == nil)
        #expect(throws: MacGatewayError.self) { try request("api_key=secret_token_123456789") }
        #expect(throws: MacGatewayError.self) { try request(mode: "bad") }
        #expect(throws: MacGatewayError.self) { try request(milestone: 0) }
        #expect(throws: MacGatewayError.self) { try request(String(repeating: "a", count: 151)) }
    }
}

extension CloudStorylineTests {
    @MainActor @Test func dataManageStorylineKeepsIdentityAndSeparatesMutedTopics() async throws {
        let user = UIMessage.companion.user(prompt: "帮我继续跟进之前那个公开新闻")
        let anchor = user.id.toHexDashString()
        let common = #""id":"track:1","subjectKey":"芯片","facet":"进度","canManage":true,"origin":"local","localDeviceId":"d","localConversationId":"owner""#
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "fp", token: "test",
            transport: { request, _ in
                let url = try #require(request.url)
                let json: String
                switch (request.httpMethod, url.path) {
                case ("GET", "/v2/proactive/storylines"):
                    json = #"{"storylines":[{\#(common),"mode":"observe","status":"observing","localAnchorMessageId":"old"}],"silentNotes":[],"deliveredFacts":[]}"#
                case ("POST", "/v2/proactive/storylines"):
                    let fields = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                    #expect(fields["subjectKey"] as? String == "芯片")
                    #expect(fields["localAnchorMessageId"] as? String == anchor)
                    #expect(fields["mode"] as? String == "active")
                    json = #"{"storyline":{\#(common),"mode":"active","status":"active","localAnchorMessageId":"\#(anchor)"}}"#
                case ("GET", "/v2/proactive/summary"):
                    json = #"{"restraint":{"mutedTopics":[{"topicKey":"topic"}]}}"#
                case ("POST", "/v2/proactive/restraint/unmute"):
                    json = #"{"restraint":{"mutedTopics":[]}}"#
                default: throw MacGatewayError.invalidResponse
                }
                return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            })
        let restored = try await CloudStorylineTool.manage("resume", args: ["id": "track:1"], client: client,
            device: "d", conversation: "owner", messages: [user], stillConnected: { true })
        #expect(restored["ok"] as? Bool == true)
        let denied = try await CloudStorylineTool.manage("resume", args: ["id": "track:1"], client: client,
            device: "d", conversation: "other", messages: [user], stillConnected: { true })
        #expect(denied["status"] as? String == "denied")
        let unmuted = try await CloudStorylineTool.manage("unmute", args: ["id": "topic"], client: client,
            device: "d", conversation: "owner", messages: [user], stillConnected: { true })
        #expect(unmuted["ok"] as? Bool == true)
    }
}

extension CloudStorylineTests {
    @Test func rejectsShortPrivateQuotesInQueryAndFacts() {
        for original in ["我怀孕了", "我的密码是123456"] {
            for inFact in [false, true] {
                #expect(throws: MacGatewayError.self) {
                    try CloudStorylineRequest(subject: inFact ? "新闻" : original, angle: "进展",
                        fact: inFact ? "原文" + original : "", device: "d", conversation: "c", anchor: "a", original: original)
                }
            }
        }
    }
}
