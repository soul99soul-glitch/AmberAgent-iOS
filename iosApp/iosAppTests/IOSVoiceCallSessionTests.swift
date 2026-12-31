import CoreLocation
import AVFoundation
import os
import UIKit
import SwiftUI
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSVoiceCallSessionTests: XCTestCase {
    func testPhoneBindingTracksRunWithoutStartingRunnerOrMarkingMinutes() {
        let slot = ChatAsyncTaskSlot(conversationId: nil, inputDigest: "phone", anchorUserMessageId: nil,
            phoneControlUserInitiated: true, providerSetting: IOSChatForegroundFixtures.makeProviderSetting(),
            params: IOSChatForegroundFixtures.makeParams(toolNames: []), toolExposureBridge: nil,
            recipeCatalogSnapshot: nil, baselineMessages: [])
        let before = IOSPhoneControlController.shared.ownerRunID
        let binding = VoicePhoneBinding(callID: "call", callGeneration: 1, conversationID: "chat",
            delegationItemID: "item", slotID: slot.slotId, slot: slot)
        slot.runId = "real"
        XCTAssertNil(binding.runID(call: "call", generation: 1, conversation: "chat", owner: slot.slotId))
        XCTAssertNil(binding.runID(call: "call", generation: 2, conversation: "chat", owner: "real"))
        XCTAssertEqual(binding.runID(call: "call", generation: 1, conversation: "chat", owner: "real"), "real")
        XCTAssertEqual(binding.runID(call: "call", generation: 1, conversation: "ChAt", owner: "real"), "real")
        XCTAssertNil(binding.runID(call: "call", generation: 1, conversation: "other", owner: "real"))
        XCTAssertNil(slot.voiceCallId)
        XCTAssertEqual(before, IOSPhoneControlController.shared.ownerRunID)
    }

    func testExplicitPhoneDelegationOverridesOnlyThisTurn() {
        let paired = VoiceHostAvailability(hasMac: true, hasCloud: true)
        let decision = VoiceHostIntentRouter.resolve(utterance: "操作当前 iPhone，打开地图",
            defaultTarget: .mac, defaultCloudMainDialogue: true, availability: paired)
        XCTAssertEqual(decision.target, .local)
        XCTAssertFalse(decision.useCloudMainDialogue)
        XCTAssertEqual(VoiceHostIntentRouter.resolve(utterance: "查一下明天的日程",
            defaultTarget: .mac, defaultCloudMainDialogue: false, availability: paired).target, .mac)
    }

    func testCascadedCancelStopsDelegationAndReturnsToListening() async {
        let settings = makeIsolatedSettingsStore()
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = StubVoiceCallTransport()
        let asr = StubVoiceASRService()
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in asr }, transportFactory: { transport })
        await session.startCall(viewModel: model, sharedSettings: settings)
        defer { session.endCall() }
        asr.onFinalTranscript?("帮我查一下")
        transport.hasActiveDelegation = true
        transport.callbacks?.onStatusChanged("正在查看", true)
        XCTAssertEqual(session.phase, .acting)
        let before = transport.cancelCount
        asr.onFinalTranscript?("取消任务")
        XCTAssertEqual(transport.cancelCount, before + 1)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertTrue(session.isActive)
    }

    func testPhoneCommandsNeverResumeOrSteerFromPartialText() {
        for word in ["停", "别点了", "先别动", "等等", "等一下"] {
            XCTAssertEqual(VoicePhoneCommand.parse(word, final: false), .pause)
        }
        for word in ["继续", "我来", "算了", "换成热的", "不要加糖"] {
            XCTAssertNil(VoicePhoneCommand.parse(word, final: false))
            XCTAssertNotNil(VoicePhoneCommand.parse(word, final: true))
        }
        XCTAssertEqual(VoiceActiveDelegationRouter.route(utterance: "帮我改成热的"), .steer(instruction: "帮我改成热的"))
        XCTAssertNil(VoicePhoneCommand.parse("帮我改成热的", final: false))
        XCTAssertEqual(VoicePhoneCommand.parse("算了", final: true), .cancel)
        for text in ["点错了，点下面那个", "返回一下", "不是这家店", "往左滑", "去搜罗森", "选第二个", "不是这个，点下面那个"] {
            XCTAssertNil(VoicePhoneCommand.parse(text, final: false))
            XCTAssertEqual(VoicePhoneCommand.parse(text, final: true), .change(text))
        }
        XCTAssertEqual(VoicePhoneCommand.parse("我来操作", final: true), .takeover)
        XCTAssertEqual(VoicePhoneCommand.parse("接着来", final: true), .resume)
        XCTAssertEqual(VoicePhoneCommand.parse("不用弄了", final: true), .cancel)
        for word in ["嗯", "好的", "你继续说", "继续？", "做到哪一步了？", "OK"] { XCTAssertNil(VoicePhoneCommand.parse(word, final: true)) }
    }

    func testDelegationCorrectionsAndProgressOnBothVoicePaths() async throws {
        for realtime in [false, true] {
            for utterance in ["点错了，点下面那个", "做到哪了？"] {
                let settings = makeIsolatedSettingsStore()
                let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
                let transport = StubVoiceCallTransport()
                transport.handlesFullDuplexAudio = realtime
                let asr = StubVoiceASRService()
                let session = VoiceCallSession(
                    permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
                    audioPipeline: StubVoiceAudioPipeline(), ttsPlayer: IOSTTSPlayer(),
                    asrFactory: { _ in asr }, transportFactory: { transport })
                await session.startCall(viewModel: model, sharedSettings: settings)
                defer { session.endCall() }
                if !realtime { asr.onFinalTranscript?("帮我找家店") }
                transport.hasActiveDelegation = true
                if realtime {
                    transport.callbacks?.onUserTranscriptDelta?("original", "去搜罗森")
                    transport.callbacks?.onDelegationStarted?("run")
                    transport.callbacks?.onUserTurnCompleted?("original", "去搜罗森")
                    XCTAssertTrue(transport.steers.isEmpty)
                }
                transport.callbacks?.onStatusChanged("正在找罗森", true)
                let before = transport.cancelCount
                if realtime {
                    transport.callbacks?.onUserTurnCompleted?("turn", utterance)
                    for _ in 0..<50 where !transport.contexts.contains(where: { $0.contains(utterance) }) {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    XCTAssertTrue(transport.contexts.contains { $0.contains(utterance) && $0.contains("正在找罗森") })
                    XCTAssertEqual(transport.callbacks?.shouldSuppressDelegation?(), true)
                } else {
                    asr.onFinalTranscript?(utterance)
                    XCTAssertTrue(session.liveAgentCaption.contains(utterance.hasPrefix("点") ? "点下面那个" : "正在找罗森"))
                }
                XCTAssertEqual(transport.steers, utterance.hasPrefix("点") ? [utterance] : [])
                XCTAssertEqual(transport.cancelCount, before)
            }
        }
    }

    func testPermissionWaitDoesNotConsumeLocationDeadline() async throws {
        final class Manager: CLLocationManager {
            var status: CLAuthorizationStatus = .notDetermined
            var requests = 0
            override var authorizationStatus: CLAuthorizationStatus { status }
            override func requestWhenInUseAuthorization() {}
            override func requestLocation() { requests += 1 }
        }
        let manager = Manager()
        let provider = IOSCurrentLocationProvider(manager: manager)
        let result = Task { try await provider.location() }
        try await Task.sleep(for: .milliseconds(8200))
        XCTAssertEqual(manager.requests, 0)
        manager.status = .authorizedWhenInUse
        provider.locationManagerDidChangeAuthorization(manager)
        provider.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(manager.requests, 1)
        let fix = CLLocation(latitude: 31, longitude: 121)
        provider.locationManager(manager, didUpdateLocations: [fix])
        let resolved = try await result.value
        XCTAssertEqual(resolved.timestamp, fix.timestamp)
    }

    func testLocationDuringAuthorizationAndCacheBoundaries() throws {
        XCTAssertTrue(CurrentLocationTool.allowsLocation(in: .inactive))
        XCTAssertTrue(CurrentLocationTool.allowsLocation(in: .active))
        XCTAssertFalse(CurrentLocationTool.allowsLocation(in: .background))
        let defaults = try XCTUnwrap(CurrentLocationTool.Options.parse(" \n\t"))
        XCTAssertNil(defaults.include_address)
        XCTAssertNil(defaults.refresh)
        XCTAssertNil(CurrentLocationTool.Options.parse("no"))
        let location = CLLocation(latitude: 31, longitude: 121)
        let fix = CurrentLocationTool.Fix(location: location, precise: true)
        XCTAssertTrue(fix.validPermission(.authorizedWhenInUse, accuracy: .fullAccuracy))
        XCTAssertFalse(fix.validPermission(.notDetermined, accuracy: .fullAccuracy))
        XCTAssertFalse(fix.validPermission(.authorizedWhenInUse, accuracy: .reducedAccuracy))
        let now = location.timestamp.addingTimeInterval(300)
        XCTAssertTrue(CurrentLocationTool.validSystemTimestamp(location.timestamp, now: now))
        XCTAssertFalse(CurrentLocationTool.validSystemTimestamp(location.timestamp, now: now.addingTimeInterval(1)))
        XCTAssertFalse(fix.usable(at: now, precise: false))
    }

    func testBusyConversationUsesCanonicalDeviceReplyKey() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: true)
        let id = KotlinUuid.companion.random()
        let canonical = id.toHexDashString().lowercased()
        let slot = ChatAsyncTaskSlot(conversationId: id, inputDigest: "busy", anchorUserMessageId: nil,
            phoneControlUserInitiated: false, providerSetting: IOSChatForegroundFixtures.makeProviderSetting(),
            params: IOSChatForegroundFixtures.makeParams(toolNames: []), toolExposureBridge: nil,
            recipeCatalogSnapshot: nil, baselineMessages: [])
        slot.isQueuedForConcurrencySlot = true
        model.runRegistry.current(for: id).registerSlot(slot)
        let compact = canonical.replacingOccurrences(of: "-", with: "")
        await model.enqueueDeviceReply(.init(key: "receipt", conversationId: compact, source: "Mac", body: "ok"))
        XCTAssertEqual(model.pendingDeviceReplies[canonical]?.map(\.key), ["receipt"])
        XCTAssertNil(model.pendingDeviceReplies[compact])
    }

    func testReplacedTransportCannotConsumeTheNextReceipt() async throws {
        let queue = VoiceDeviceReplies()
        let old = StubVoiceCallTransport()
        let replacement = StubVoiceCallTransport()
        var resume: CheckedContinuation<Void, Never>?
        old.beforeInjection = { await withCheckedContinuation { resume = $0 } }
        let first = CrossDeviceReply(key: "a", conversationId: "conv", source: "Mac", body: "第一条")
        let second = CrossDeviceReply(key: "b", conversationId: "conv", source: "Mac", body: "第二条")
        for reply in [first, second] { XCTAssertTrue(queue.accept(reply, activeConversation: "conv")) }
        queue.deliver(to: old, realtime: true) { _ in XCTFail() }
        for _ in 0..<50 where resume == nil { await Task.yield() }
        let pending = try XCTUnwrap(resume)
        queue.deliver(to: replacement, realtime: true) { _ in XCTFail() }
        for _ in 0..<50 where replacement.contexts.isEmpty { await Task.yield() }
        XCTAssertEqual(replacement.contexts, [first.prompt])
        pending.resume()
        for _ in 0..<50 where old.contexts.isEmpty { await Task.yield() }
        XCTAssertEqual(old.contexts.count, 1)
        XCTAssertTrue(queue.deliver(to: replacement, realtime: false) { XCTAssertEqual($0, second.spoken) })
        XCTAssertFalse(queue.deliver(to: replacement, realtime: false) { _ in XCTFail() })
    }

    func testLocationCachePrecisionAndPermissionResults() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults))
        let tools = model.makeTextGenerationParams().tools
        let declaration = try XCTUnwrap(tools.first { $0.name == "get_current_location" })
        XCTAssertFalse(declaration.needsApproval)
        XCTAssertTrue(declaration.allowsAutoApproval)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName(declaration.name, input: "{}"), .pure)
        let location = CLLocation(coordinate: .init(latitude: 31.2304, longitude: 121.4737),
                                  altitude: 0, horizontalAccuracy: 35, verticalAccuracy: 1, timestamp: Date())
        let fix = CurrentLocationTool.Fix(location: location, precise: true, address: ["city": "上海市", "street": "南京东路"])
        XCTAssertTrue(fix.usable(at: location.timestamp.addingTimeInterval(60), precise: true))
        XCTAssertFalse(fix.usable(at: location.timestamp.addingTimeInterval(61), precise: false))
        XCTAssertFalse(CurrentLocationTool.Fix(location: location, precise: false).usable(at: location.timestamp, precise: true))
        func json(_ value: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
        }
        let coarse = try json(fix.output(precise: false, includeAddress: true, cached: true))
        XCTAssertEqual(coarse["latitude"] as? Double, 31.23)
        XCTAssertEqual(coarse["formattedAddress"] as? String, "上海市")
        XCTAssertNil(coarse["street"])
        XCTAssertEqual(coarse["cached"] as? Bool, true)
        let exact = try json(fix.output(precise: true, includeAddress: false, cached: false))
        XCTAssertEqual(exact["longitude"] as? Double, 121.4737)
        XCTAssertNil(exact["formattedAddress"])
        XCTAssertEqual(try json(CurrentLocationTool.permissionFailure(.denied))["errorCode"] as? String, "permission_denied")
        XCTAssertEqual(try json(CurrentLocationTool.permissionFailure(.restricted))["permissionStatus"] as? String, "restricted")
    }

    func testAcceptedMacTaskIsNotAnnouncedAsFinished() {
        let reply = CrossDeviceReply(call: .init(callId: "job", status: "completed", result: .object(["accepted": .bool(true)])),
                                    owner: .init(conversationId: "a", deviceId: "mac", deviceName: "Mac", tool: "mac_run_task"))
        XCTAssertTrue(reply.spoken.contains("已接手"))
        XCTAssertFalse(reply.spoken.contains("已完成"))
        XCTAssertFalse(reply.prompt.contains("completed"))
    }

    func testCommittedDeviceReplyIsScopedBoundedAndDeliveredOnce() async {
        let queue = VoiceDeviceReplies()
        let transport = StubVoiceCallTransport()
        let reply = CrossDeviceReply(key: "device-call:1", conversationId: "A", source: "Mac",
                                     succeeded: false, body: String(repeating: "甲", count: 900))
        XCTAssertFalse(queue.accept(reply, activeConversation: "B"))
        XCTAssertFalse(queue.deliver(to: transport, realtime: false) { _ in XCTFail() })
        XCTAssertTrue(queue.accept(reply, activeConversation: "a"))
        XCTAssertTrue(queue.accept(reply, activeConversation: "a"))
        XCTAssertTrue(queue.deliver(to: transport, realtime: true) { _ in XCTFail() })
        for _ in 0..<20 where transport.contexts.isEmpty { await Task.yield() }
        XCTAssertEqual(transport.contexts, [reply.prompt])
        XCTAssertEqual(transport.channels, [.speakable])
        XCTAssertTrue(reply.prompt.contains("failed"))
        XCTAssertTrue(reply.prompt.contains("Mac"))
        XCTAssertTrue(reply.prompt.contains("完整内容"))
        XCTAssertLessThan(reply.prompt.count, 800)
        XCTAssertFalse(queue.deliver(to: transport, realtime: false) { _ in XCTFail() })
        let newCall = VoiceDeviceReplies()
        XCTAssertTrue(newCall.accept(reply, activeConversation: "a"))
        var spoken = [String]()
        newCall.deliver(to: transport, realtime: false) { spoken.append($0) }
        XCTAssertEqual(spoken, [reply.spoken])
    }

    func testExpectedDeviceReplyRequiresMatchingOwnerAndExpires() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        PendingDeviceReply.track(.init(conversationId: "A", target: "mac"), id: "rt", defaults: defaults)
        XCTAssertFalse(PendingDeviceReply.claim(id: "rt", conversationId: "B", source: "mac", defaults: defaults))
        XCTAssertFalse(PendingDeviceReply.claim(id: "rt", conversationId: "A", source: "phone", defaults: defaults))
        XCTAssertTrue(PendingDeviceReply.claim(id: "rt", conversationId: "a", source: "mac", defaults: defaults))
        XCTAssertFalse(PendingDeviceReply.claim(id: "rt", conversationId: "A", source: "mac", defaults: defaults))
        PendingDeviceReply.track(.init(conversationId: "A", target: "mac", expires: .distantPast), id: "old", defaults: defaults)
        XCTAssertFalse(PendingDeviceReply.claim(id: "old", conversationId: "A", source: "mac", defaults: defaults))
    }

    func testAssistantGroupingBreaksAtDeviceBoundary() {
        let mac = ChatCrossDeviceAttributionMetadata.makeMessage(dedupeKey: "1", text: "A", sourceLabel: "Mac")
        let phone = ChatCrossDeviceAttributionMetadata.makeMessage(dedupeKey: "2", text: "B", sourceLabel: "M261DB")
        let local = UIMessage.companion.assistant(prompt: "本机")
        XCTAssertFalse(ChatMessageProjector.isAssistantContinuation(at: 1, in: [local, phone]))
        XCTAssertFalse(ChatMessageProjector.isAssistantContinuation(at: 1, in: [phone, local]))
        XCTAssertFalse(ChatMessageProjector.isAssistantContinuation(at: 1, in: [mac, phone]))
        XCTAssertTrue(ChatMessageProjector.isAssistantContinuation(at: 1, in: [mac, mac]))
        let second = ChatCrossDeviceAttributionMetadata.makeMessage(dedupeKey: "3", text: "C", sourceLabel: "M261DB")
        let projection = NativeTimelineProjector.build(messages: [local, mac, phone, second], event: .conversationLoaded)
        XCTAssertEqual(projection.entries.filter { $0.kind == .message }.map(\.isAssistantContinuation),
                       [false, false, false, true])
    }

    func testPeerVoiceInstructions() {
        let instructions = CodexRealtimePromptBuilder.buildInstructions(agentName: "Amber")
        XCTAssertTrue(instructions.contains("delegate_to_main_brain"))
        XCTAssertTrue(instructions.contains("异步回执会自动推送"))
        XCTAssertTrue(instructions.contains("get_current_location"))
    }


    override func tearDown() {
        VoiceCallRuntimeRegistry.shared.resetForTesting()
        super.tearDown()
    }

    func testRealtimeToolHangupWaitsForNewFarewellAfterCompletedTurn() async throws {
        for mode in [IOSVoiceCallEngineMode.geminiLive, .dashscopeRealtime, .codexRealtime] {
            let settings = makeIsolatedSettingsStore()
            let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
            let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = IOSConversationStore(baseDirectory: dir)
            await store.bootstrap()
            vm.conversationStore = store
            vm.reloadFromStore()
            let transport = StubVoiceCallTransport()
            transport.handlesFullDuplexAudio = true
            let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
                audioPipeline: StubVoiceAudioPipeline(), transportFactory: { transport }, postCallDigestEnabled: false)
            await session.startCall(viewModel: vm, sharedSettings: settings)
            defer { session.endCall() }
            session.callEngineMode = mode
            let events = try XCTUnwrap(transport.callbacks)
            let id = try XCTUnwrap(vm.currentConversationId?.toHexDashString())
            let epoch = try XCTUnwrap(session.toolEpoch(for: id))
            events.onAssistantTurnCompleted()
            _ = session.endFromTool(conversationID: id, expectedEpoch: epoch, immediate: false)
            try await Task.sleep(for: .milliseconds(1_150))
            XCTAssertTrue(session.isActive, "Previous completion must not end \(mode)")
            events.onAssistantTextDelta("晚安")
            if mode.usesRealtimePCM { events.onPlaybackProgress?(10, 100) }
            else { events.onAudioLevelsChanged?(0, 0.3) }
            events.onAssistantTurnCompleted()
            try await Task.sleep(for: .milliseconds(1_150))
            XCTAssertTrue(session.isActive, "Wait for the last audio in \(mode)")
            if mode.usesRealtimePCM { events.onPlaybackProgress?(110, 0) }
            else { events.onAudioLevelsChanged?(0, 0) }
            for _ in 0..<35 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(session.isActive)
        }
    }

    func testRealtimeHangupWaitsForOutputAndClearsOldTimer() async throws {
        let hangup = VoiceCallGracefulHangup()
        var ended = 0
        hangup.request(realtime: true) { ended += 1 }
        hangup.updateRealtimeOutput(level: 0.2)
        hangup.realtimeTurnFinished()
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(ended, 0)

        hangup.updateRealtimeOutput(level: 0)
        hangup.reset()
        hangup.request(realtime: true) { ended += 1 }
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(ended, 0)

        hangup.realtimeTurnFinished()
        for _ in 0..<30 where ended == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(ended, 1)
    }

    // MARK: - Semantic Endpointing, Backchannel Guard & Barge-in Policies

    func testSemanticEndpointingDistinguishesCompleteVsIncompleteClauses() {
        XCTAssertEqual(VoiceSemanticEndpointingPolicy.regularSilenceSeconds, 1.05, accuracy: 0.001)
        XCTAssertEqual(VoiceSemanticEndpointingPolicy.incompleteClauseSilenceSeconds, 1.75, accuracy: 0.001)
        XCTAssertEqual(
            VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(forPartialTranscript: "帮我查一下明天的天气"),
            VoiceSemanticEndpointingPolicy.regularSilenceSeconds,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(forPartialTranscript: "我想问一下，"),
            VoiceSemanticEndpointingPolicy.incompleteClauseSilenceSeconds,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(forPartialTranscript: "然后呢"),
            VoiceSemanticEndpointingPolicy.incompleteClauseSilenceSeconds,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(forPartialTranscript: "I wanted to ask and"),
            VoiceSemanticEndpointingPolicy.incompleteClauseSilenceSeconds,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSemanticEndpointingPolicy.recommendedSilenceDuration(
                forPartialTranscript: "帮我查一下明天的天气",
                patienceFloorSeconds: VoiceSemanticEndpointingPolicy.postBargeInPatienceFirstFloorSeconds
            ),
            2.40,
            accuracy: 0.001
        )
        XCTAssertEqual(VoiceSemanticEndpointingPolicy.postBargeInPatienceFloor(consecutiveRapidInterruptions: 0), 0, accuracy: 0.001)
        XCTAssertEqual(VoiceSemanticEndpointingPolicy.postBargeInPatienceFloor(consecutiveRapidInterruptions: 1), 2.40, accuracy: 0.001)
        XCTAssertEqual(VoiceSemanticEndpointingPolicy.postBargeInPatienceFloor(consecutiveRapidInterruptions: 2), 3.20, accuracy: 0.001)
        XCTAssertEqual(VoiceSemanticEndpointingPolicy.postBargeInPatienceFloor(consecutiveRapidInterruptions: 4), 3.20, accuracy: 0.001)
    }

    func testBargeInPolicyMatchesModeRouteBackchannelsAndExplicitStopCommands() {
        XCTAssertTrue(VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: .auto, route: .speaker))
        XCTAssertTrue(VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: .auto, route: .bluetooth))

        XCTAssertFalse(VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: .headphonesOnly, route: .speaker))
        XCTAssertFalse(VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: .headphonesOnly, route: .receiver))
        XCTAssertTrue(VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: .headphonesOnly, route: .bluetooth))
        XCTAssertTrue(VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: .headphonesOnly, route: .headphones))
        XCTAssertFalse(VoiceBargeInPolicy.shouldTriggerAutomaticBargeIn(mode: .pushToTalk, route: .bluetooth))

        // Lightweight backchannels vs real utterances
        XCTAssertTrue(VoiceBargeInPolicy.isLightweightBackchannel("嗯"))
        XCTAssertTrue(VoiceBargeInPolicy.isLightweightBackchannel("好的。"))
        XCTAssertTrue(VoiceBargeInPolicy.isLightweightBackchannel("ok"))
        XCTAssertFalse(VoiceBargeInPolicy.isLightweightBackchannel("好的，那帮我改一下明天的日程"))

        // Explicit stop commands
        XCTAssertTrue(VoiceBargeInPolicy.isExplicitStopCommand("停"))
        XCTAssertTrue(VoiceBargeInPolicy.isExplicitStopCommand("先别发了"))
        XCTAssertTrue(VoiceBargeInPolicy.isExplicitStopCommand("stop"))
        XCTAssertFalse(VoiceBargeInPolicy.isExplicitStopCommand("帮我查一下停车场"))
    }

    func testVoiceActivityDetectorRequiresSustained220msSpeechForBargeIn() {
        var vad = VoiceActivityDetector()
        let sampleRate = 16_000.0
        // 50ms voice-like 440Hz sine wave frame (800 samples)
        let frameSamples: [Float] = (0..<800).map { i in
            Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sampleRate)) * 0.12
        }

        // 4 frames = 200ms -> not yet >= 220ms
        for _ in 0..<4 {
            let eval = vad.process(samples: frameSamples, sampleRate: sampleRate, isAgentSpeaking: true)
            XCTAssertTrue(eval.isSpeechFrame)
            XCTAssertFalse(eval.triggeredBargeIn)
        }
        // 5th frame = 250ms -> triggers barge-in once
        let fifth = vad.process(samples: frameSamples, sampleRate: sampleRate, isAgentSpeaking: true)
        XCTAssertTrue(fifth.triggeredBargeIn)
        // Subsequent continuous frame does not double-fire
        let sixth = vad.process(samples: frameSamples, sampleRate: sampleRate, isAgentSpeaking: true)
        XCTAssertFalse(sixth.triggeredBargeIn)
    }

    func testWAVEncoderAnd180msReadyCueProduceValidRiffWave() {
        let samples: [Int16] = [0, 1000, -1000, 500]
        let wav = WAVAudioEncoder.encodeMono16BitPCM(samples: samples, sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + samples.count * 2)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: wav[36..<40], as: UTF8.self), "data")

        let readyCue = VoiceAudioPipeline.makeReadyCueWAV()
        // 180ms @ 16kHz 16-bit mono = 2880 samples * 2 bytes + 44 header = 5804 bytes
        XCTAssertEqual(readyCue.count, 44 + 2880 * 2)
        XCTAssertEqual(String(decoding: readyCue.prefix(4), as: UTF8.self), "RIFF")

        let reconnectingCue = VoiceAudioPipeline.makeReconnectingCueWAV()
        // 200ms @ 16kHz 16-bit mono = 3200 samples * 2 bytes + 44 header = 6444 bytes
        XCTAssertEqual(reconnectingCue.count, 44 + 3200 * 2)
        XCTAssertEqual(String(decoding: reconnectingCue.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertNotEqual(reconnectingCue, readyCue)

        let disconnectedCue = VoiceAudioPipeline.makeDisconnectedCueWAV()
        // 310ms @ 16kHz 16-bit mono = 4960 samples * 2 bytes + 44 header = 9964 bytes
        XCTAssertEqual(disconnectedCue.count, 44 + 4960 * 2)
        XCTAssertEqual(String(decoding: disconnectedCue.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertNotEqual(disconnectedCue, reconnectingCue)
    }

    func testReconnectPolicyDistinguishesRecoverableVsUnrecoverableErrors() {
        XCTAssertEqual(VoiceCallReconnectPolicy.defaultBackoffSeconds, [1.0, 2.5, 5.0])
        XCTAssertEqual(
            VoiceCallReconnectPolicy.reconnectingStatusLine(attempt: 1, totalAttempts: 3),
            "网络中断，正在重连（1/3）…"
        )
        XCTAssertTrue(VoiceCallReconnectPolicy.isRecoverable(error: CodexRealtimeError.webRTCFailure("ICE disconnected")))
        XCTAssertTrue(VoiceCallReconnectPolicy.isRecoverable(error: CodexRealtimeError.sidebandConnectFailed(statusCode: 503, message: "Service Unavailable")))
        XCTAssertTrue(VoiceCallReconnectPolicy.isRecoverable(reason: "实时语音网络通道已中断"))
        XCTAssertTrue(VoiceCallReconnectPolicy.isRecoverable(reason: "实时语音控制通道已断开：The network connection was lost."))

        XCTAssertFalse(VoiceCallReconnectPolicy.isRecoverable(error: CodexRealtimeError.notSignedIn))
        XCTAssertFalse(VoiceCallReconnectPolicy.isRecoverable(error: CodexRealtimeError.httpFailure(statusCode: 401, message: "Unauthorized")))
        XCTAssertFalse(VoiceCallReconnectPolicy.isRecoverable(error: CodexRealtimeError.httpFailure(statusCode: 403, message: "Forbidden")))
        XCTAssertFalse(VoiceCallReconnectPolicy.isRecoverable(error: CodexRealtimeError.serverError(code: "insufficient_quota", message: "quota exceeded")))
        XCTAssertFalse(VoiceCallReconnectPolicy.isRecoverable(reason: "当前账号实时语音额度不足"))
        XCTAssertFalse(VoiceCallReconnectPolicy.isRecoverable(reason: "需要麦克风权限才能给 Agent 打电话"))
    }

    // MARK: - Dynamic Spoken Prompt Injection & Revocation

    func testVoiceCallPromptIsInjectedOnlyWhileActiveAndRevokedOnEnd() {
        let sharedSettings = makeIsolatedSettingsStore()
        let convId = UUID().uuidString.lowercased()
        let userMsg = UIMessage.companion.user(prompt: "今天天气怎么样")

        let builder = ChatRuntimeContextBuilder(
            sharedSettings: sharedSettings,
            mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(),
            miniAppRuntimeEnabled: false,
            conversationId: convId,
            promptRendererVersion: .v1
        )

        // Before call: no voice call prompt
        let before = builder.injectingRuntimeContext(into: [userMsg], coalesceSystemMessages: false)
        XCTAssertFalse(containsVoicePrompt(in: before))

        // During call: spoken style prompt (with stop vs backchannel rules) is injected for this conversation only
        VoiceCallRuntimeRegistry.shared.activate(conversationId: convId)
        let during = builder.injectingRuntimeContext(into: [userMsg], coalesceSystemMessages: false)
        XCTAssertTrue(containsVoicePrompt(in: during))
        XCTAssertTrue(VoiceCallPromptPolicy.spokenStylePrompt.contains("先别发了"))
        XCTAssertTrue(VoiceCallPromptPolicy.spokenStylePrompt.contains("附和"))

        // Different conversation must NOT receive the voice call prompt
        let otherBuilder = ChatRuntimeContextBuilder(
            sharedSettings: sharedSettings,
            mcpTools: [],
            miniAppRepository: IOSMiniAppRepository(),
            miniAppRuntimeEnabled: false,
            conversationId: UUID().uuidString.lowercased(),
            promptRendererVersion: .v1
        )
        let other = otherBuilder.injectingRuntimeContext(into: [userMsg], coalesceSystemMessages: false)
        XCTAssertFalse(containsVoicePrompt(in: other))

        // After hang-up: immediately revoked
        VoiceCallRuntimeRegistry.shared.deactivate(conversationId: convId)
        let after = builder.injectingRuntimeContext(into: [userMsg], coalesceSystemMessages: false)
        XCTAssertFalse(containsVoicePrompt(in: after))
    }

    func testV2VoicePromptPrecedesOriginalTextAndAudioOnlyInActiveConversation() throws {
        let id = UUID().uuidString.lowercased()
        var builder = ChatRuntimeContextBuilder(
            sharedSettings: makeIsolatedSettingsStore(), mcpTools: [], miniAppRepository: IOSMiniAppRepository(),
            miniAppRuntimeEnabled: false, conversationId: id, promptRendererVersion: .v2
        )
        let audio = UIMessagePart.Audio(url: "file:///voice.mp3", fileName: "voice.mp3", mime: "audio/mpeg", metadata: nil)
        let user = UIMessage(id: KotlinUuid.companion.random(), role: .user,
            parts: [UIMessagePart.Text(text: "听一下", metadata: nil), audio], annotations: [],
            createdAt: chatNowLocalDateTime(), finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        func render() -> [UIMessage] {
            builder.injectingRuntimeContext(into: [user], coalesceSystemMessages: false)
        }
        func hasSpokenPrompt() -> Bool {
            render().contains { $0.toText().contains(VoiceCallPromptPolicy.spokenStylePrompt) }
        }
        XCTAssertFalse(hasSpokenPrompt())
        VoiceCallRuntimeRegistry.shared.activate(conversationId: id)
        defer { VoiceCallRuntimeRegistry.shared.deactivate(conversationId: id) }
        let during = render()
        XCTAssertFalse(containsVoicePrompt(in: during))
        let sent = try XCTUnwrap(during.last { $0.role == .user })
        XCTAssertEqual(sent.id, user.id)
        let envelope = try XCTUnwrap(sent.parts.first as? UIMessagePart.Text)
        XCTAssertTrue(ChatRuntimeContextBuilder.isDynamicEnvelopePart(envelope))
        XCTAssertTrue(envelope.text.contains(VoiceCallPromptPolicy.spokenStylePrompt))
        XCTAssertEqual(ChatRuntimeContextBuilder.realUserText(of: sent), "听一下")
        XCTAssertEqual((sent.parts.last as? UIMessagePart.Audio)?.url, audio.url)
        XCTAssertEqual(user.parts.count, 2)
        builder.conversationId = UUID().uuidString.lowercased()
        XCTAssertFalse(hasSpokenPrompt())
        VoiceCallRuntimeRegistry.shared.deactivate(conversationId: id)
        builder.conversationId = id
        XCTAssertFalse(hasSpokenPrompt())
    }

    // MARK: - VoiceCallSession Inline Failure, Fine-Grained Phases, Ready Cue, Haptics & Backchannel Guard

    func testPermissionDenialEntersInlineFailedStateWithErrorHapticAndDismiss() async {
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let deniedChecker = StubPermissionChecker(granted: false, message: "麦克风权限已关闭", needsSettings: true)
        let pipeline = StubVoiceAudioPipeline()
        let session = VoiceCallSession(
            permissionChecker: deniedChecker,
            audioPipeline: pipeline,
            ttsPlayer: IOSTTSPlayer()
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)

        XCTAssertEqual(session.phase, .failed)
        XCTAssertFalse(session.isActive)
        XCTAssertTrue(session.keepsCallSurfaceVisible)
        XCTAssertEqual(session.errorMessage, "麦克风权限已关闭")
        XCTAssertTrue(session.requiresSettingsRedirect)
        XCTAssertEqual(session.errorHapticToken, 1)
        XCTAssertFalse(pipeline.started)

        session.dismissFailedState()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.keepsCallSurfaceVisible)
    }

    func testImmersiveAudioStartupFailureReturnsToInlineRetry() async {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let pipeline = StubVoiceAudioPipeline()
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline, ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in StubVoiceASRService() }, transportFactory: { StubVoiceCallTransport() }
        )
        pipeline.onStart = { [weak session] in
            XCTAssertEqual(session?.phase, .connecting)
            session?.togglePresentationMode()
            XCTAssertEqual(session?.presentationMode, .immersiveOrb)
            throw NSError(domain: "AudioStart", code: 1, userInfo: [NSLocalizedDescriptionKey: "测试失败"])
        }
        await session.startCall(viewModel: vm, sharedSettings: settings)
        XCTAssertEqual(session.presentationMode, .inlineTalkBar)
        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.keepsCallSurfaceVisible)
        XCTAssertTrue(session.errorMessage?.contains("测试失败") == true)
        XCTAssertFalse(session.requiresSettingsRedirect)
        pipeline.onStart = nil
        await session.retryLastCall()
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.errorMessage)
        session.endCall()
    }

    func testImmersiveSpeechFallbackDenialRestoresInlineSettingsAndDismiss() async throws {
        let settings = makeIsolatedSettingsStore()
        var prefs = settings.voiceSettings
        prefs.asrMode = .geminiTranscribeLive
        settings.voiceSettings = prefs
        try settings.saveGeminiLiveConfiguration(apiKey: "test", baseUrl: GeminiLiveWireProtocol.defaultApiKeyBaseUrl)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let asr = StubVoiceASRService()
        var openedSettings = false
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false,
                                                     denySpeech: true, onOpenSettings: { openedSettings = true }),
            audioPipeline: StubVoiceAudioPipeline(), ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in asr }, transportFactory: { StubVoiceCallTransport() }
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        XCTAssertEqual(session.phase, .listening)
        session.togglePresentationMode()
        asr.onFallbackToSystemRequested?(GeminiTranscribeWireProtocol.networkFallbackNotice)
        for _ in 0..<100 where session.phase != .failed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.presentationMode, .inlineTalkBar)
        XCTAssertEqual(session.phase, .failed)
        XCTAssertTrue(session.keepsCallSurfaceVisible)
        XCTAssertEqual(session.errorMessage, GeminiTranscribeWireProtocol.systemUnavailableNotice)
        XCTAssertTrue(session.requiresSettingsRedirect)
        session.openSystemSettings()
        XCTAssertTrue(openedSettings)
        session.dismissFailedState()
        XCTAssertFalse(session.keepsCallSurfaceVisible)
        XCTAssertFalse(session.requiresSettingsRedirect)
    }

    func testHangupWhilePermissionPromptIsPendingDoesNotConnectLate() async {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let permission = DeferredVoiceCallPermissionChecker()
        let pipeline = StubVoiceAudioPipeline()
        let session = VoiceCallSession(permissionChecker: permission, audioPipeline: pipeline, ttsPlayer: IOSTTSPlayer())

        let start = Task { await session.startCall(viewModel: vm, sharedSettings: settings) }
        await fulfillment(of: [permission.requested], timeout: 2)
        XCTAssertEqual(session.phase, .connecting)
        session.endCall()
        permission.continuation?.resume(returning: (true, nil, false))
        await start.value

        XCTAssertFalse(session.isActive)
        XCTAssertFalse(pipeline.started)
        XCTAssertEqual(pipeline.readyCueCount, 0)
        XCTAssertFalse(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: vm.currentConversationId?.toHexDashString()))
    }

    func testLateCrossDeviceAnswerCompletesWithoutSpeakingIntoNextCall() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let gateway = MacGatewayStore(defaults: settings.defaults, loadToken: { _ in nil },
                                      saveToken: { _, _ in true }, deleteToken: { _ in })
        let client = MacGatewayClient(addrs: ["test.invalid"], port: 443, fingerprint: "", token: "test",
            transport: { request, _ in
                let url = try XCTUnwrap(request.url)
                let id = url.deletingLastPathComponent().lastPathComponent
                let body = #"{"resolved":true,"id":"\#(id)","status":"answered"}"#
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        gateway.configureForTesting(connection: .init(gatewayId: "test", name: "Test", addrs: ["test.invalid"],
                                                      port: 443, fingerprint: "", deviceId: "phone"), client: client)
        let submitted = expectation(description: "first decision applied, acknowledgement still pending")
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        gateway.activeCrossDeviceCardStatusUpdater = { id, status, _ in
            guard id == "approval:first" else { return }
            XCTAssertEqual(status, .done)
            submitted.fulfill()
            for await _ in gate { break }
        }
        let first = StubVoiceCallTransport()
        let second = StubVoiceCallTransport()
        first.handlesFullDuplexAudio = true
        second.handlesFullDuplexAudio = true
        var transports = [first, second]
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            approvalGateway: gateway, audioPipeline: StubVoiceAudioPipeline(), ttsPlayer: IOSTTSPlayer(),
            transportFactory: { transports.removeFirst() }, postCallDigestEnabled: false
        )
        defer { session.endCall() }
        func answer(_ id: String, option: String, using transport: StubVoiceCallTransport) {
            gateway.pendingCrossDeviceApprovals = [IOSPendingApprovalItem(
                id: id, kind: "ask_user", toolCallId: id, toolName: "ask_user", detail: "出发日期？",
                highRisk: false, riskLevel: "L1", requiresLocalApproval: false,
                options: ["周一", option], createdAtMs: 1, pairingDeviceId: "phone"
            )]
            session.pollPendingInteractionOnce()
            transport.callbacks?.onAudioLevelsChanged?(0.3, 0)
            transport.callbacks?.onUserTurnCompleted?(id, "第二项")
        }
        await session.startCall(viewModel: vm, sharedSettings: settings)
        answer("first", option: "周五", using: first)
        await fulfillment(of: [submitted], timeout: 2)
        session.endCall()
        await session.startCall(viewModel: vm, sharedSettings: settings)
        release.finish()
        for _ in 0..<100 where !gateway.busyCrossDeviceApprovalIds.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(gateway.busyCrossDeviceApprovalIds.isEmpty)
        XCTAssertTrue(gateway.pendingCrossDeviceApprovals.isEmpty)
        answer("second", option: "周日", using: second)
        for _ in 0..<100 where !second.contexts.contains(where: { $0.contains("已把你的选择") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(second.contexts.contains { $0.contains("周五") })
        XCTAssertEqual(second.contexts.filter { $0.contains("已把你的选择「周日」") }.count, 1)
    }

    func testRemoteVoiceReplyRequiresMatchingReceiptAndIgnoresOtherReplies() {
        let receipt = MacGatewayCloudDialogueReceipt(
            eventId: "input", requestId: "request", topicId: "topic", workItemIds: ["work"],
            state: .received, replayed: false, soulRevision: nil
        )
        var result = MacGatewayCloudDialogueEvent(
            seq: 2, id: "event", kind: .taskResult, role: "assistant", text: "完成回复",
            topicId: "topic", workItemId: "other", outcome: .completed, causedByRequestId: "other-request"
        )
        XCTAssertFalse(CascadedVoiceCallTransport.isReply(result, to: receipt))
        result.workItemId = "work"
        XCTAssertFalse(CascadedVoiceCallTransport.isReply(result, to: receipt))
        result.causedByRequestId = "request"
        XCTAssertTrue(CascadedVoiceCallTransport.isReply(result, to: receipt))
        result.text = ""
        XCTAssertTrue(CascadedVoiceCallTransport.isReply(result, to: receipt))
        result.outcome = .failed
        XCTAssertTrue(CascadedVoiceCallTransport.isReply(result, to: receipt))
        result.outcomeUnknown = true
        XCTAssertFalse(CascadedVoiceCallTransport.isReply(result, to: receipt))
        result.outcomeUnknown = false
        result.kind = .processEvent
        XCTAssertFalse(CascadedVoiceCallTransport.isReply(result, to: receipt))
    }

    func testSessionDefaultsToInlineTalkBarCoversFineGrainedStatesReadyCueBackchannelsAndTimelineSummary() async {
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let permissionChecker = StubPermissionChecker(granted: true, message: nil, needsSettings: false)
        let pipeline = StubVoiceAudioPipeline()
        let asr = StubVoiceASRService()
        let transport = StubVoiceCallTransport()
        let audioBackend = StubCallAudioBackend()
        let ttsPlayer = IOSTTSPlayer(cloudSynthesizer: StubCallCloudTTS(), playbackBackend: audioBackend)

        let cloudProfile = TtsEngineProfile(
            id: "call-cloud",
            name: "Call Cloud",
            provider: .openaiCompatible,
            baseUrl: "https://api.openai.com/v1",
            apiKeyRef: nil,
            linkedChatProviderId: nil,
            groupId: nil,
            model: "gpt-4o-mini-tts",
            voiceId: "coral",
            speed: 1.0,
            instructions: "",
            streaming: true
        )
        sharedSettings.upsertTtsProfile(cloudProfile, apiKey: "sk-call-test", activate: true)

        let session = VoiceCallSession(
            permissionChecker: permissionChecker,
            audioPipeline: pipeline,
            ttsPlayer: ttsPlayer,
            asrFactory: { _ in asr },
            transportFactory: { transport }
        )

        // 1. Start call -> defaults to in-place TalkBar, enters listening, plays 180ms ready cue & fires .start haptic
        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(session.presentationMode, .inlineTalkBar)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNotNil(session.callStartedAt)
        XCTAssertEqual(pipeline.readyCueCount, 1)
        XCTAssertEqual(session.readyHapticToken, 1)
        XCTAssertTrue(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: vm.currentConversationId?.toHexDashString()))

        // 2. Toggle optional Immersive Orb <-> Inline TalkBar
        session.togglePresentationMode()
        XCTAssertEqual(session.presentationMode, .immersiveOrb)
        session.togglePresentationMode()
        XCTAssertEqual(session.presentationMode, .inlineTalkBar)

        // 3. User starts speaking -> listening transitions to .hearing
        pipeline.onSpeechActivityChanged?(true)
        XCTAssertEqual(session.phase, .hearing)

        // 4. User finishes speaking -> thinking -> tool execution transitions to .acting
        asr.onFinalTranscript?("帮我总结今天的待办事项")
        XCTAssertEqual(session.phase, .thinking)
        XCTAssertEqual(session.turnCount, 1)
        for _ in 0..<20 where transport.submittedUtterances.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(transport.submittedUtterances, ["帮我总结今天的待办事项"])

        transport.callbacks?.onStatusChanged("正在查看待办清单…", true)
        XCTAssertEqual(session.phase, .acting)
        XCTAssertEqual(session.activeStatusLine, "正在查看待办清单…")

        // Lightweight backchannel ("嗯") while acting does NOT cancel the active tool or spawn a new turn
        session.handleCommittedUserTranscript("嗯")
        XCTAssertEqual(session.phase, .acting)
        XCTAssertEqual(transport.cancelCount, 0)
        XCTAssertEqual(session.turnCount, 1)

        // 5. Assistant streams text -> speaking
        transport.callbacks?.onAssistantTextDelta("今天一共有两件重点事情，第一件是下午三点开会。")
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertTrue(pipeline.lastIsAgentSpeaking)

        // Automatic voice detection must keep the current turn until speech is classified.
        pipeline.onBargeInDetected?()
        asr.onFinalTranscript?("嗯。")
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(transport.cancelCount, 0)

        XCTAssertEqual(asr.lastSilenceFloor, 0)

        // Manual interruption still fades audio immediately.
        session.interruptAndListen()
        XCTAssertEqual(session.phase, .interrupted)
        XCTAssertEqual(session.interruptedHapticToken, 1)
        XCTAssertEqual(transport.cancelCount, 1)
        XCTAssertEqual(audioBackend.lastInterruptFadeOutMs, 50)
        XCTAssertEqual(asr.lastSilenceFloor, 2.4)
        XCTAssertEqual(asr.startCount, 4)

        // Lightweight backchannel right after interruption settles back to listening without spawning a redundant turn
        asr.onFinalTranscript?("好的")
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(session.turnCount, 1)

        // Explicit stop command cancels without spawning a new LLM turn
        asr.onFinalTranscript?("先别发了")
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(session.turnCount, 1)
        XCTAssertEqual(transport.cancelCount, 2)
        XCTAssertEqual(asr.lastSilenceFloor, 0)

        // 7. Hang up -> revokes prompt, stops pipeline, appends lightweight call summary to main timeline
        session.elapsedSeconds = 198 // 03:18
        let messagesBeforeEnd = vm.messages.count
        session.endCall()

        XCTAssertEqual(session.phase, .ended)
        XCTAssertFalse(pipeline.started)
        XCTAssertFalse(VoiceCallRuntimeRegistry.shared.isActive(forConversationId: vm.currentConversationId?.toHexDashString()))
        XCTAssertEqual(vm.messages.count, messagesBeforeEnd + 1)
        let summaryText = (vm.messages.last?.parts.first as? UIMessagePart.Text)?.text
        XCTAssertEqual(summaryText, "📞 语音通话 · 03:18")
    }

    func testSwitchingConversationFlushesPendingVoiceTurnsAndCardToOriginalConversation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        vm.conversationStore = store
        vm.reloadFromStore()
        let original = try XCTUnwrap(vm.currentConversationId)
        let transport = StubVoiceCallTransport()
        transport.handlesFullDuplexAudio = true
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), transportFactory: { transport }
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        transport.callbacks?.onUserTranscriptDelta?("u", "切换前的问题")
        transport.callbacks?.onAssistantTranscriptDelta?("还没讲完", false)

        _ = await store.newConversation()
        vm.reloadFromStore()
        XCTAssertNotEqual(vm.currentConversationId, original)
        session.endIfConversationChanged(to: vm.currentConversationId?.toHexDashString())
        XCTAssertTrue(vm.messages.isEmpty)
        // Wait for the actual hangup write before reopening the original conversation.
        for _ in 0..<200 {
            if let saved = await store.messages(for: original), saved.contains(where: ChatMessageProjector.isVoiceCallSummaryCard) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.selectConversation(id: original)
        vm.reloadFromStore()
        let visible = vm.messages.filter(ChatMessageProjector.isVisibleInTimeline)
        XCTAssertEqual(visible.count, 1)
        let card = try XCTUnwrap(visible.first.flatMap(ChatVoiceCallMetadata.summaryCard(for:)))
        XCTAssertEqual(ChatVoiceCallMetadata.transcriptEntries(forCallId: card.callId, in: vm.messages).map(\.text),
                       ["切换前的问题", "还没讲完"])
    }

    func testCascadedCallFoldsLocalUserAndStreamingReplyIntoPersistedCard() async throws {
        typealias Fixtures = IOSChatForegroundFixtures
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let settings = makeIsolatedSettingsStore()
        var voice = settings.voiceSettings
        voice.callEngineMode = .cascaded
        settings.voiceSettings = voice
        let configured = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Test", apiKey: "test", baseUrl: "https://example.test/v1", modelName: "Test", modelId: "test"
        ))
        settings.setCurrentChatModelId(try XCTUnwrap(configured.models.first).id.description())
        let provider = IOSChatProgressStreamingProvider()
        let db = IosDatabaseFactory.shared.createDatabase(atFilePath: directory.appendingPathComponent("runs.db").path)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings,
                               searchTransport: IOSForegroundNoopSearchTransport(),
                               auxiliaryTextProvider: IOSChatScriptedStreamingProvider(streams: []),
                               agentRuntimeDao: db.agentRuntimeDao())
        vm.conversationStore = store
        vm.kernelTextProviderOverrideForTesting = provider
        vm.reloadFromStore()
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(),
            ttsPlayer: IOSTTSPlayer(cloudSynthesizer: StubCallCloudTTS(), playbackBackend: StubCallAudioBackend()),
            asrFactory: { _ in StubVoiceASRService() }
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        session.handleCommittedUserTranscript("到家了吗")
        for _ in 0..<500 where provider.callCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(provider.callCount, 1)
        // The current turn has a separate <current_time> text part in its provider request.
        let spokenInput = try XCTUnwrap(provider.latestMessages.last(where: { $0.role == .user }))
        XCTAssertTrue(spokenInput.parts.contains { ($0 as? UIMessagePart.Text)?.text == "到家了吗" })
        provider.emit(Fixtures.streamChunk(delta: Fixtures.assistantText("到了")))
        for _ in 0..<500 where !vm.messages.contains(where: { $0.toText() == "到了" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(vm.messages.contains { ChatMessageProjector.isVoiceCallTranscript($0) && $0.toText() == "到了" })
        XCTAssertTrue(vm.messages.filter(ChatMessageProjector.isVisibleInTimeline).isEmpty)
        provider.finishRound()
        for _ in 0..<500 where vm.isGenerationActive { try await Task.sleep(for: .milliseconds(10)) }
        session.endCall()
        _ = await vm.persistMessages(state: vm.currentRun.state)
        vm.reloadFromStore()
        let visible = vm.messages.filter(ChatMessageProjector.isVisibleInTimeline)
        XCTAssertEqual(visible.count, 1)
        let card = try XCTUnwrap(visible.first.flatMap(ChatVoiceCallMetadata.summaryCard(for:)))
        XCTAssertEqual(card.turnCount, 1)
        XCTAssertEqual(ChatVoiceCallMetadata.transcriptEntries(forCallId: card.callId, in: vm.messages).map(\.text),
                       ["到家了吗", "到了"])

        vm.inputText = "电话里你说什么了？"
        XCTAssertTrue(vm.sendMessage())
        for _ in 0..<500 where provider.callCount < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let request = provider.latestMessages
        XCTAssertTrue(request.contains { $0.role == .user && $0.toText() == "到家了吗" })
        XCTAssertTrue(request.contains { $0.role == .assistant && $0.toText() == "到了" })
        let followupInput = try XCTUnwrap(request.last(where: { $0.role == .user }))
        XCTAssertTrue(followupInput.parts.contains { ($0 as? UIMessagePart.Text)?.text == "电话里你说什么了？" })
        provider.finishRound()
        for _ in 0..<500 where vm.isGenerationActive { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testTransientAudioInterruptionPausesAndRecoversWithoutEndingCall() async {
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let pipeline = StubVoiceAudioPipeline()
        let asr = StubVoiceASRService()
        let transport = StubVoiceCallTransport()
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in asr },
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(session.phase, .listening)
        let asrStartsBefore = asr.startCount

        // Transient interruption began: keep call alive, pause ASR, surface status.
        pipeline.onSessionInterrupted?(true)
        XCTAssertTrue(session.isActive)
        XCTAssertTrue(pipeline.started)
        XCTAssertEqual(session.activeStatusLine, "音频暂时中断，等待恢复…")
        XCTAssertGreaterThan(asr.stopCount, 0)

        session.toggleMute()
        session.toggleMute()
        XCTAssertEqual(asr.startCount, asrStartsBefore)

        // Interruption ended: reactivate audio pipeline & resume listening without hanging up.
        pipeline.onSessionInterrupted?(false)
        pipeline.onSessionInterrupted?(false)
        for _ in 0..<50 where pipeline.resumeCount == 0 || session.activeStatusLine != nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pipeline.resumeCount, 1)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.activeStatusLine)
        XCTAssertGreaterThan(asr.startCount, asrStartsBefore)

        session.endCall()
    }

    func testUnrecoverableAudioInterruptionFailsCallCleanly() async {
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let pipeline = StubVoiceAudioPipeline()
        pipeline.resumeError = CocoaError(.fileNoSuchFile)
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in StubVoiceASRService() },
            transportFactory: { StubVoiceCallTransport() }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        XCTAssertEqual(session.phase, .listening)

        pipeline.onSessionInterrupted?(true)
        pipeline.onSessionInterrupted?(false)
        for _ in 0..<50 where session.phase != .failed {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pipeline.resumeCount, 1)
        XCTAssertEqual(session.phase, .failed)
        XCTAssertFalse(pipeline.started)
        XCTAssertEqual(session.errorMessage, "通话音频中断后未能恢复，请重试。")
    }

    func testPipelineIgnoresStartupInterruptionAndOneWayReasonsWithoutStallingCall() async throws {
        let center = NotificationCenter()
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let asr = StubVoiceASRService()
        let transport = StubVoiceCallTransport()

        var activationCount = 0
        let engineRunning = OSAllocatedUnfairLock(initialState: true)
        let pipeline = VoiceAudioPipeline(
            notificationCenter: center,
            isAppForegroundActive: { true },
            interruptionProbeDelays: [.milliseconds(20)],
            foregroundReturnProbeDelay: .milliseconds(20),
            configChangeDebounceDelay: .milliseconds(20),
            configChangeBackoffDelay: .milliseconds(25),
            activateAndStartOverride: { _ in
                activationCount += 1
                if activationCount == 1 {
                    // Interruption arriving during initial session/engine startup must not poison the new call.
                    center.post(
                        name: AVAudioSession.interruptionNotification,
                        object: nil,
                        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
                    )
                    try? await Task.sleep(for: .milliseconds(20))
                }
                engineRunning.withLock { $0 = true }
            },
            probeSessionReactivationOverride: { true },
            engineRunningOverride: { engineRunning.withLock { $0 } }
        )

        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in asr },
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        defer { session.endCall() }

        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.activeStatusLine)
        XCTAssertEqual(activationCount, 1)
        let initialASRStarts = asr.startCount
        XCTAssertGreaterThan(initialASRStarts, 0)

        // One-way `.appWasSuspended` and `.routeDisconnected` `.began` notifications have no `.ended`.
        // When the engine stopped, the pipeline must recover silently instead of stalling in interruption status.
        engineRunning.withLock { $0 = false }
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionInterruptionReasonKey: UInt(1) // AVAudioSession.InterruptionReason.appWasSuspended
            ]
        )
        for _ in 0..<50 where activationCount < 2 || asr.startCount <= initialASRStarts {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(activationCount, 2)
        XCTAssertNil(session.activeStatusLine)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertGreaterThan(asr.startCount, initialASRStarts)

        let asrStartsBeforeRouteDisconnect = asr.startCount
        engineRunning.withLock { $0 = false }
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.routeDisconnected.rawValue
            ]
        )
        for _ in 0..<50 where activationCount < 3 || asr.startCount <= asrStartsBeforeRouteDisconnect {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(activationCount, 3)
        XCTAssertNil(session.activeStatusLine)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertGreaterThan(asr.startCount, asrStartsBeforeRouteDisconnect)
    }

    func testPipelineScopesConfigChangeToActiveEngineAndRecoversDroppedInterruptionEnded() async throws {
        let center = NotificationCenter()
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let asr = StubVoiceASRService()
        let transport = StubVoiceCallTransport()

        let activeEngineToken = NSObject()
        let unrelatedEngineToken = NSObject()
        let activeEngineID = ObjectIdentifier(activeEngineToken)
        var activationCount = 0
        var inPlaceRestartCount = 0
        let engineRunning = OSAllocatedUnfairLock(initialState: true)
        let canReactivateSession = OSAllocatedUnfairLock(initialState: false)
        let foregroundActive = true

        let pipeline = VoiceAudioPipeline(
            notificationCenter: center,
            isAppForegroundActive: { foregroundActive },
            interruptionProbeDelays: [.milliseconds(25), .milliseconds(25)],
            foregroundReturnProbeDelay: .milliseconds(20),
            configChangeDebounceDelay: .milliseconds(20),
            configChangeBackoffDelay: .milliseconds(25),
            activateAndStartOverride: { _ in
                activationCount += 1
                engineRunning.withLock { $0 = true }
            },
            inPlaceRestartOverride: {
                inPlaceRestartCount += 1
                engineRunning.withLock { $0 = true }
                return true
            },
            probeSessionReactivationOverride: { canReactivateSession.withLock { $0 } },
            engineRunningOverride: { engineRunning.withLock { $0 } },
            activeEngineIDOverride: { activeEngineID }
        )

        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in asr },
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        defer { session.endCall() }
        XCTAssertEqual(activationCount, 1)

        // Configuration change from an unrelated/discarded AVAudioEngine must be ignored.
        engineRunning.withLock { $0 = false }
        center.post(name: .AVAudioEngineConfigurationChange, object: unrelatedEngineToken)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(activationCount, 1)
        XCTAssertEqual(inPlaceRestartCount, 0)
        XCTAssertNil(session.activeStatusLine)

        // Configuration change for the active stopped engine recovers IN-PLACE without re-running
        // setCategory/session reactivation or flashing interruption status.
        let asrStartsBeforeConfigRecovery = asr.startCount
        center.post(name: .AVAudioEngineConfigurationChange, object: activeEngineToken)
        for _ in 0..<50 where inPlaceRestartCount < 1 || asr.startCount <= asrStartsBeforeConfigRecovery {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(inPlaceRestartCount, 1)
        XCTAssertEqual(activationCount, 1)
        XCTAssertNil(session.activeStatusLine)
        XCTAssertEqual(session.phase, .listening)

        // Real interruption `.began` pauses call while interrupter holds audio (probe refused).
        canReactivateSession.withLock { $0 = false }
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.default.rawValue
            ]
        )
        for _ in 0..<50 where session.activeStatusLine != "音频暂时中断，等待恢复…" {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.activeStatusLine, "音频暂时中断，等待恢复…")
        try? await Task.sleep(for: .milliseconds(70))
        XCTAssertEqual(session.activeStatusLine, "音频暂时中断，等待恢复…")
        XCTAssertEqual(activationCount, 1)

        // Even if iOS drops `.ended`, returning active when session is free recovers automatically.
        let asrStartsBeforeResume = asr.startCount
        canReactivateSession.withLock { $0 = true }
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        for _ in 0..<50 where session.activeStatusLine != nil || activationCount < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(activationCount, 2)
        XCTAssertNil(session.activeStatusLine)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertGreaterThan(asr.startCount, asrStartsBeforeResume)
    }

    func testRapidIOUnitConfigChangeLoopDegradesVoiceProcessingThenCircuitBreaksCleanly() async throws {
        let center = NotificationCenter()
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let asr = StubVoiceASRService()
        let transport = StubVoiceCallTransport()

        let activeEngineToken = NSObject()
        let activeEngineID = ObjectIdentifier(activeEngineToken)
        var rebuildVoiceProcessingFlags: [Bool] = []
        var inPlaceRestartCount = 0
        let engineRunning = OSAllocatedUnfairLock(initialState: true)
        let activeUsesVP = OSAllocatedUnfairLock(initialState: true)
        var shouldFailEscalatedResume = false

        let pipeline = VoiceAudioPipeline(
            notificationCenter: center,
            isAppForegroundActive: { true },
            interruptionProbeDelays: [.milliseconds(20)],
            foregroundReturnProbeDelay: .milliseconds(20),
            configChangeDebounceDelay: .milliseconds(15),
            configChangeBackoffDelay: .milliseconds(20),
            configRecoveryWindowSeconds: 5.0,
            activateAndStartOverride: { useVP in
                if shouldFailEscalatedResume {
                    throw CocoaError(.featureUnsupported)
                }
                rebuildVoiceProcessingFlags.append(useVP)
                activeUsesVP.withLock { $0 = useVP }
                engineRunning.withLock { $0 = true }
            },
            inPlaceRestartOverride: {
                inPlaceRestartCount += 1
                engineRunning.withLock { $0 = true }
                return true
            },
            probeSessionReactivationOverride: { true },
            engineRunningOverride: { engineRunning.withLock { $0 } },
            activeEngineIDOverride: { activeEngineID },
            hasVoiceProcessingOverride: { activeUsesVP.withLock { $0 } }
        )

        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in asr },
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        defer { session.endCall() }
        XCTAssertEqual(rebuildVoiceProcessingFlags, [true])
        XCTAssertFalse(pipeline.isVoiceProcessingDisabledForSession)

        // 1st & 2nd rapid iounit stops: recover in-place without tearing down VPIO or re-running setCategory.
        for expected in 1...2 {
            engineRunning.withLock { $0 = false }
            center.post(name: .AVAudioEngineConfigurationChange, object: activeEngineToken)
            for _ in 0..<50 where inPlaceRestartCount < expected {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        XCTAssertEqual(inPlaceRestartCount, 2)
        XCTAssertEqual(rebuildVoiceProcessingFlags, [true])
        XCTAssertFalse(pipeline.isVoiceProcessingDisabledForSession)

        // 3rd rapid iounit stop while VPIO is active: circuit-breaks VPIO and rebuilds ONCE with voiceProcessing = false.
        engineRunning.withLock { $0 = false }
        center.post(name: .AVAudioEngineConfigurationChange, object: activeEngineToken)
        for _ in 0..<50 where rebuildVoiceProcessingFlags.count < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pipeline.isVoiceProcessingDisabledForSession)
        XCTAssertEqual(rebuildVoiceProcessingFlags, [true, false])
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.activeStatusLine)

        // Even if non-VP stops keep firing relentlessly, the hard circuit breaker stops the storm cleanly.
        for expected in 3...5 {
            engineRunning.withLock { $0 = false }
            center.post(name: .AVAudioEngineConfigurationChange, object: activeEngineToken)
            for _ in 0..<50 where inPlaceRestartCount < expected {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        shouldFailEscalatedResume = true
        engineRunning.withLock { $0 = false }
        center.post(name: .AVAudioEngineConfigurationChange, object: activeEngineToken)
        for _ in 0..<100 where session.phase != .failed {
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.phase, .failed)
        XCTAssertEqual(session.errorMessage, "通话音频中断后未能恢复，请重试。")
    }

    func testVoiceActivityDetectorAt48kHzAndInlineTalkBarASRErrorVisibility() async {
        // 48 kHz iPhone microphone recording a 150 Hz male voice fundamental (~0.00625 raw ZCR)
        // must still pass VAD after sample-rate normalization so TalkBar turns green (.hearing).
        var vad = VoiceActivityDetector()
        let sampleRate = 48_000.0
        let samples: [Float] = (0..<1024).map { i in
            Float(sin(2.0 * Double.pi * 150.0 * Double(i) / sampleRate)) * 0.09
        }
        let eval = vad.process(samples: samples, sampleRate: sampleRate, isAgentSpeaking: false)
        XCTAssertTrue(eval.isSpeechFrame)
        XCTAssertGreaterThan(eval.normalizedLevel, 0.3)

        // Inline TalkBar must surface ASR errors via fallbackNotice rather than silently swallowing them.
        let sharedSettings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let pipeline = StubVoiceAudioPipeline()
        let asr = StubVoiceASRService()
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: IOSTTSPlayer(),
            asrFactory: { _ in asr },
            transportFactory: { StubVoiceCallTransport() }
        )
        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        defer { session.endCall() }

        asr.onError?("语音识别中断：测试错误")
        XCTAssertEqual(session.errorMessage, "语音识别中断：测试错误")
        XCTAssertEqual(session.fallbackNotice, "语音识别中断：测试错误")
    }

    func testStandardVoiceCallStreamsMiniMaxProfileAndReturnsToListeningAfterPreview() async throws {
        let sharedSettings = makeIsolatedSettingsStore()
        let miniMax = TtsEngineProfile(
            id: "minimax-zhao",
            name: "MiniMax",
            provider: .minimax,
            baseUrl: "https://api.minimaxi.com/v1",
            apiKeyRef: nil,
            linkedChatProviderId: nil,
            groupId: nil,
            model: "speech-2.8-hd",
            voiceId: "zhao_kuangyin_henan_v2",
            speed: 0.80,
            instructions: "",
            streaming: true
        )
        _ = try XCTUnwrap(sharedSettings.upsertTtsProfile(miniMax, apiKey: "sk-minimax-test", activate: true))

        let synthesizer = RecordingMiniMaxCallTTS()
        let audioBackend = StubCallAudioBackend()
        let ttsPlayer = IOSTTSPlayer(cloudSynthesizer: synthesizer, playbackBackend: audioBackend)

        // 1. Standalone preview succeeds.
        ttsPlayer.speak(
            text: "你好，这是 Amber 的语音试听。",
            profile: sharedSettings.activeTtsProfile(),
            apiKey: sharedSettings.resolvedTtsApiKey(for: miniMax),
            baseUrl: sharedSettings.resolvedTtsBaseUrl(for: miniMax),
            manageAudioKeepAlive: false
        )
        for _ in 0..<50 where audioBackend.playedCount < 1 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(audioBackend.playedCount, 1)
        audioBackend.finishCurrent()
        for _ in 0..<50 where ttsPlayer.isSpeaking {
            try? await Task.sleep(for: .milliseconds(10))
        }

        // 2. Standard cascaded voice call streams reply using the exact MiniMax configuration.
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: sharedSettings.defaults), sharedSettings: sharedSettings)
        let pipeline = StubVoiceAudioPipeline()
        let asr = StubVoiceASRService()
        let transport = StubVoiceCallTransport()
        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: ttsPlayer,
            asrFactory: { _ in asr },
            transportFactory: { transport }
        )

        await session.startCall(viewModel: vm, sharedSettings: sharedSettings)
        defer { session.endCall() }
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.activeStatusLine)

        asr.onFinalTranscript?("你在吗")
        XCTAssertEqual(session.phase, .thinking)

        transport.callbacks?.onAssistantTextDelta("在呢，有啥事儿直接说。")
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<50 where audioBackend.playedCount < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.phase, .speaking)
        let callRequest = try XCTUnwrap(synthesizer.recordedRequests().last)
        XCTAssertEqual(callRequest.profile.provider, .minimax)
        XCTAssertEqual(callRequest.profile.model, "speech-2.8-hd")
        XCTAssertEqual(callRequest.profile.voiceId, "zhao_kuangyin_henan_v2")
        XCTAssertEqual(callRequest.profile.speed, 0.80, accuracy: 0.001)
        XCTAssertEqual(callRequest.baseUrl, "https://api.minimaxi.com/v1")

        audioBackend.finishCurrent()
        for _ in 0..<50 where session.phase != .listening {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.activeStatusLine)

        // A confirmed interruption can span the last TTS chunk while ASR is still transcribing.
        asr.onFinalTranscript?("接着说")
        transport.callbacks?.onAssistantTextDelta("接着说故事。")
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<50 where audioBackend.playedCount < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.phase, .speaking)
        pipeline.onSpeechActivityChanged?(true)
        pipeline.onBargeInDetected?()
        XCTAssertEqual(asr.lastSilenceFloor, 2.4)
        asr.onPartialTranscript?("先等等")
        audioBackend.finishCurrent()
        for _ in 0..<50 where session.phase == .speaking {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.phase, .hearing)
        XCTAssertEqual(session.liveUserTranscript, "先等等")
        XCTAssertEqual(asr.lastSilenceFloor, 2.4)
        asr.onFinalTranscript?("先等等，我有个问题")
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 2.4)
        XCTAssertEqual(session.phase, .thinking)
        XCTAssertEqual(session.turnCount, 3)
    }

    func testRapidBargeInEscalatesPatienceFloorAndResetsAfterCleanReplyOrLateInterrupt() async throws {
        let sharedSettings = makeIsolatedSettingsStore()
        var prefs = sharedSettings.voiceSettings
        prefs.callEngineMode = .cascaded
        sharedSettings.voiceSettings = prefs
        let cloudProfile = TtsEngineProfile(
            id: "patience-cloud-tts", name: "Patience Cloud TTS", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "gpt-4o-mini-tts", voiceId: "coral", speed: 1.0, instructions: "", streaming: true
        )
        sharedSettings.upsertTtsProfile(cloudProfile, apiKey: "sk-patience-test", activate: true)

        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: sharedSettings.defaults),
            sharedSettings: sharedSettings,
            autoGenerateResponses: false
        )
        let pipeline = StubVoiceAudioPipeline()
        let asr = StubVoiceASRService()
        let transport = StubVoiceCallTransport()
        let audioBackend = StubCallAudioBackend()
        let ttsPlayer = IOSTTSPlayer(cloudSynthesizer: StubCallCloudTTS(), playbackBackend: audioBackend)
        @MainActor final class FakeUptimeClock { var now: TimeInterval = 100.0 }
        let clock = FakeUptimeClock()

        let session = VoiceCallSession(
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline,
            ttsPlayer: ttsPlayer,
            asrFactory: { _ in asr },
            transportFactory: { transport },
            postCallDigestEnabled: false,
            uptimeProvider: { clock.now }
        )

        await session.startCall(viewModel: viewModel, sharedSettings: sharedSettings)
        defer { session.endCall() }
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastSilenceFloor ?? -1, 0, accuracy: 0.001)

        // 1. Interrupt during `.thinking` -> first rapid barge-in raises floor to 2.4s.
        asr.onFinalTranscript?("我想说一件事")
        XCTAssertEqual(session.phase, .thinking)
        clock.now += 0.4
        session.interruptAndListen()
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 2.40, accuracy: 0.001)
        XCTAssertEqual(asr.lastSilenceFloor ?? -1, 2.40, accuracy: 0.001)

        // 2. Consecutive rapid interrupt within 5s of `.speaking` onset -> escalates to 3.2s.
        asr.onFinalTranscript?("等等还没说完")
        clock.now += 0.3
        transport.callbacks?.onAssistantTextDelta("好的我来帮你看看。")
        XCTAssertEqual(session.phase, .speaking)
        // Time spent waiting for the first synthesized chunk is not speaking time.
        clock.now += 6
        for _ in 0..<50 where audioBackend.playedCount < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(audioBackend.playedCount, 1)
        clock.now += 5
        pipeline.onSpeechActivityChanged?(true)
        pipeline.onBargeInDetected?()
        XCTAssertEqual(asr.lastSilenceFloor, 3.2)
        XCTAssertEqual(session.phase, .speaking)
        clock.now += 4
        pipeline.onBargeInDetected?()
        asr.onFinalTranscript?("前面还有个细节")
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 3.20, accuracy: 0.001)
        XCTAssertEqual(asr.lastSilenceFloor ?? -1, 3.20, accuracy: 0.001)

        // 3. A third consecutive rapid interrupt stays capped at 3.2s.
        transport.callbacks?.onStatusChanged("处理中", true)
        XCTAssertEqual(session.phase, .acting)
        clock.now += 0.2
        session.interruptAndListen()
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 3.20, accuracy: 0.001)
        XCTAssertEqual(asr.lastSilenceFloor ?? -1, 3.20, accuracy: 0.001)

        // 4. Completing a full turn cleanly resets patience floor back to 0.
        asr.onFinalTranscript?("好我说完了")
        clock.now += 0.5
        transport.callbacks?.onAssistantTextDelta("收到，已经记下来了。")
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<50 where audioBackend.playedCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        audioBackend.finishCurrent()
        for _ in 0..<50 where session.phase != .listening {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastSilenceFloor ?? -1, 0, accuracy: 0.001)

        // 5. Late interruption (> 5.0s into a long spoken reply) does NOT trigger rapid-barge-in patience.
        asr.onFinalTranscript?("给我讲个长一点的故事")
        clock.now += 0.5
        transport.callbacks?.onAssistantTextDelta("从前有一座海边灯塔，守塔人每天晚上都会点亮温暖的灯光。")
        XCTAssertEqual(session.phase, .speaking)
        for _ in 0..<50 where audioBackend.playedCount < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(audioBackend.playedCount, 3)
        clock.now += 7.5 // > 5.0s
        session.interruptAndListen()
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastSilenceFloor ?? -1, 0, accuracy: 0.001)

        // 6. Brief noise triggering barge-in VAD with no transcript must not deadlock `.hearing` or leak patience when TTS finishes.
        asr.onFinalTranscript?("继续说")
        clock.now += 0.5
        transport.callbacks?.onAssistantTextDelta("好的，接下来是第二段。")
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<50 where audioBackend.playedCount < 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.phase, .speaking)
        clock.now += 1.0
        pipeline.onSpeechActivityChanged?(true)
        pipeline.onBargeInDetected?()
        pipeline.onSpeechActivityChanged?(false)
        audioBackend.finishCurrent()
        for _ in 0..<50 where session.phase == .speaking {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(session.activeEndpointSilenceFloorSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(asr.lastSilenceFloor ?? -1, 0, accuracy: 0.001)
    }

    // MARK: - Helpers

    func testCascadedLyricsFollowActualPlaybackAndReturnToLatest() async throws {
        let settings = makeIsolatedSettingsStore()
        let profile = TtsEngineProfile(id: "lyrics-call", name: "Read", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "tts", voiceId: "coral", speed: 1, instructions: "", streaming: true)
        settings.upsertTtsProfile(profile, apiKey: "test-only", activate: true)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = StubVoiceCallTransport()
        let playback = StubCallAudioBackend()
        let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(),
            ttsPlayer: IOSTTSPlayer(cloudSynthesizer: StubCallCloudTTS(), playbackBackend: playback),
            asrFactory: { _ in StubVoiceASRService() }, transportFactory: { transport })
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        session.handleCommittedUserTranscript("说三句。")
        let lines = ["第一句来了。", "听好。", "听好。"]
        transport.callbacks?.onAssistantTextDelta(lines.joined())
        transport.callbacks?.onAssistantTurnCompleted()
        XCTAssertEqual(session.lyrics.lines, ["说三句。"] + lines)
        for index in lines.indices {
            for _ in 0..<100 where playback.playedCount <= index { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(playback.playedCount, index + 1)
            XCTAssertEqual(session.speakingSentenceIndex, index)
            XCTAssertEqual(session.lyrics.focus, index + 1)
            playback.finishCurrent()
        }
        XCTAssertEqual(session.phase, .listening)
        XCTAssertNil(session.speakingSentenceIndex)
        XCTAssertEqual(session.lyrics.focus, session.lyrics.lines.count - 1)
    }

    func testRealtimeLyricsFollowBufferThroughTranscriptCompletion() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = StubVoiceCallTransport()
        transport.handlesFullDuplexAudio = true
        let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), transportFactory: { transport })
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        session.callEngineMode = .geminiLive
        let events = try XCTUnwrap(transport.callbacks)
        let reply = "第一句。第二句。第三句。"
        events.onAssistantTextDelta(reply)
        events.onPlaybackProgress?(100, 300)
        XCTAssertEqual(session.lyrics.focus, 0)
        events.onPlaybackProgress?(210, 190)
        XCTAssertEqual(session.lyrics.focus, 1)
        events.onPlaybackProgress?(210, 400)
        XCTAssertEqual(session.lyrics.focus, 1)
        events.onAssistantTranscriptCompleted?(reply, false)
        events.onAssistantTurnCompleted()
        events.onRealtimePhaseChanged?(.listening)
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(session.lyrics.focus, 1)
        events.onPlaybackProgress?(610, 0)
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(session.lyrics.focus, 2)
        XCTAssertNil(session.speakingSentenceIndex)
        events.onUserTranscriptDelta?(nil, "再说一遍")
        XCTAssertEqual(session.lyrics.lines.last, "再说一遍")
        XCTAssertEqual(session.lyrics.focus, 3)
    }

    func testLyricsReturnRequiresManualDepartureAndResetsNearFocus() {
        func position(_ y: CGFloat, height: CGFloat = 40) -> VoiceLyricsFocus {
            .position(of: CGRect(x: 0, y: y, width: 300, height: height), viewportHeight: 500)
        }
        let following = VoiceLyricsFocus.centered
        XCTAssertEqual(following.updating(to: position(234), scrollPhase: .interacting, overflows: true), .centered)
        XCTAssertEqual(following.updating(to: position(410), scrollPhase: .interacting, overflows: false), .centered)
        XCTAssertEqual(following.updating(to: position(410), scrollPhase: .animating, overflows: true), .centered)
        XCTAssertEqual(following.updating(to: position(410), scrollPhase: .idle, overflows: true), .centered)
        let browsing = following.updating(to: position(410), scrollPhase: .interacting, overflows: true)
        XCTAssertEqual(browsing, .below)
        XCTAssertEqual(browsing.updating(to: position(210), scrollPhase: .decelerating, overflows: true), .centered)
        XCTAssertEqual(browsing.updating(to: position(410), scrollPhase: .idle, overflows: false), .centered)
        XCTAssertEqual(following.updating(to: position(50), scrollPhase: .decelerating, overflows: true), .above)
        XCTAssertEqual(position(-100, height: 500), .centered)
    }

    func testReadingLyricsPresentation() async throws {
        let settings = makeIsolatedSettingsStore()
        let profile = TtsEngineProfile(id: "lyrics", name: "Read", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "tts", voiceId: "coral", speed: 1, instructions: "", streaming: true)
        settings.upsertTtsProfile(profile, apiKey: "test-only", activate: true)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = StubVoiceCallTransport()
        let pipeline = StubVoiceAudioPipeline()
        let playback = StubCallAudioBackend()
        let player = IOSTTSPlayer(cloudSynthesizer: StubCallCloudTTS(), playbackBackend: playback)
        let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: pipeline, ttsPlayer: player,
            asrFactory: { _ in StubVoiceASRService() }, transportFactory: { transport })
        await session.startCall(viewModel: vm, sharedSettings: settings, agentDisplayName: "赵匡胤")
        defer { session.endCall() }
        session.showLiveTranscript = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: VoiceCallImmersiveOverlayView(
            session: session, ttsLevelMeter: player.levelMeter, onPickFile: {}
        ))
        window.rootViewController = host
        window.overrideUserInterfaceStyle = .dark
        window.isHidden = false
        defer { window.isHidden = true }
        func capture(_ name: String, region: CGRect? = nil) async throws {
            try await Task.sleep(for: .milliseconds(650))
            let image = UIGraphicsImageRenderer(bounds: region ?? window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let bottom = window.bounds.maxY - window.safeAreaInsets.bottom
        let controls = CGRect(x: 0, y: bottom - 146, width: window.bounds.width,
                              height: 146 + window.safeAreaInsets.bottom)
        session.toggleSpeakerRoute()
        XCTAssertEqual(session.audioRoute, .receiver)
        pipeline.onInputLevelChanged?(0.56)
        try await capture("voice-listening", region: controls)
        pipeline.onInputLevelChanged?(0)
        session.toggleSpeakerRoute()
        XCTAssertEqual(session.audioRoute, .speaker)
        let text = """
        船夫收了桨，小舟从桥下缓缓穿过。
        云从山后升起，慢慢拂过湖面。
        远处的渔船亮起一点灯火。
        今夜没有风，水面像一面镜子，映着满天星斗。
        岸边的茶楼还没打烊。
        隔着半扇窗，有人在弹一支旧曲。
        琴声时断时续，最后一声落在水里。
        我问船夫，还要多久才能到岸。
        他指了指前面那排柳树。
        柳梢轻轻碰着船篷。
        转过一道弯，石阶就在眼前。
        一只猫蹲在最下面那级台阶上。
        它望了我一眼，又转过头去。
        船夫把缆绳系在木桩上。
        我回头去看，湖面已经起了薄雾。
        只有那一点灯火还在。
        """
        session.handleCommittedUserTranscript("今晚读点什么？")
        let reply = "读一段西湖的夜色吧。" + text.replacingOccurrences(of: "\n", with: "")
        transport.callbacks?.onAssistantTextDelta(reply)
        transport.callbacks?.onAssistantTurnCompleted()
        XCTAssertEqual(session.recentCaptions.suffix(2), ["今晚读点什么？", reply])
        XCTAssertEqual(session.lyrics.focus, 1)
        playback.onOutputLevelChanged?(0.42)
        try await capture("voice-captions")
        let file = SelectedDocumentReadResult(fileName: "湖上夜话.md", fileType: "text", totalBytes: Int64(text.utf8.count),
            bytesRead: text.utf8.count, characterCount: text.count, preview: text, isTruncated: false, note: nil)
        XCTAssertTrue(session.sendCallText("", file: file))
        for _ in 0..<100 where session.reading.state == .idle { try await Task.sleep(for: .milliseconds(10)) }
        session.jumpToReadingChunk(at: 2)
        XCTAssertEqual(session.reading.currentIndex, 2)
        XCTAssertEqual(session.reading.chunks.count, 16)
        session.setReadingRate(1.25)
        playback.onOutputLevelChanged?(0.08)
        try await capture("voice-quiet", region: controls)
        playback.onOutputLevelChanged?(0.78)
        try await capture("voice-reading")
        try await capture("voice-controls", region: controls)
        session.pauseReadingManually()
        XCTAssertEqual(player.levelMeter.outputLevel, 0)
        try await capture("voice-paused", region: controls)
        pipeline.currentRoute = .bluetooth
        pipeline.onRouteChanged?(.bluetooth)
        session.toggleMute()
        session.toggleLiveTranscript()
        try await capture("voice-muted-headphones", region: controls)
    }

    func testReadingManualPauseAndJumpBoundaries() {
        var reading = VoiceReading()
        reading.start(title: "月色", chunks: ["甲", "乙"])
        reading.pause(manually: true)
        reading.pause()
        reading.jump(to: -1)
        reading.jump(to: 2)
        XCTAssertEqual(reading.state, .pausedManually)
        XCTAssertNil(reading.current)
        reading.apply(.resume)
        XCTAssertEqual(reading.current, "甲")
        reading.pause()
        XCTAssertEqual(reading.state, .pausedForChat)
        reading.jump(to: 1)
        XCTAssertEqual(reading.current, "乙")
        reading.apply(.skip)
        XCTAssertEqual(reading.state, .completed)
        reading.apply(.resume)
        XCTAssertEqual(reading.current, "甲")
    }

    func testReadingMarkdownAndBoundaries() {
        XCTAssertEqual(VoiceReading.split("# 第一章\n\n> **月光**和[星星](https://example.org)\n---\n_夜_ *风* \u{60}雨\u{60}"),
                       ["第一章\n\n月光和星星\n\n夜 风 雨"])
        let sentence = String(repeating: "风", count: 95) + "。"
        let text = String(repeating: sentence, count: 15)
        let pieces = VoiceReading.split(text)
        XCTAssertEqual(pieces.joined(), text)
        XCTAssertEqual(pieces.count, 3)
        XCTAssertTrue(pieces.allSatisfy { $0.hasSuffix("。") && $0.count <= 600 })
        let long = String(repeating: "花", count: 630) + "。"
        XCTAssertEqual(VoiceReading.split(long), [long])
    }

    func testReadingTypedMessageUsesOnlyCallTransport() async throws {
        for realtime in [true, false] {
            let settings = makeIsolatedSettingsStore()
            let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
            let transport = StubVoiceCallTransport()
            transport.handlesFullDuplexAudio = realtime
            let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
                audioPipeline: StubVoiceAudioPipeline(), asrFactory: { _ in StubVoiceASRService() }, transportFactory: { transport })
            await session.startCall(viewModel: vm, sharedSettings: settings)
            defer { session.endCall() }
            XCTAssertTrue(session.sendCallText("用一句话回答"))
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(vm.messages.filter { $0.role == .user && $0.toText() == "用一句话回答" }.count, 1)
            XCTAssertFalse(vm.isGenerationActive)
            if realtime {
                XCTAssertTrue(transport.contexts.last?.contains("用一句话回答") == true)
                XCTAssertEqual(transport.channels.last ?? nil, .speakable)
            } else {
                XCTAssertEqual(transport.submittedUtterances, ["用一句话回答"])
            }
        }
    }

    func testReadingAutomaticContinuationAndInterruptions() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = StubVoiceCallTransport()
        transport.handlesFullDuplexAudio = true
        let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), transportFactory: { transport })
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        let text = ["甲","乙","丙"].map { String(repeating: $0, count: 420) + "。" }.joined(separator: "\n\n")
        let file = SelectedDocumentReadResult(fileName: "月色.md", fileType: "text", totalBytes: Int64(text.utf8.count),
            bytesRead: text.utf8.count, characterCount: text.count, preview: text, isTruncated: false, note: nil)
        XCTAssertTrue(session.sendCallText("", file: file))
        for _ in 0..<60 where transport.contexts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.reading.title, "月色")
        XCTAssertEqual(session.reading.chunks.count, 3)
        XCTAssertTrue(transport.contexts.last?.contains("甲") == true)
        XCTAssertFalse(vm.isGenerationActive)
        XCTAssertTrue(vm.messages.contains { $0.role == .user && $0.toText().contains("月色.md") })
        transport.callbacks?.onAssistantTranscriptCompleted?("甲", false)
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertEqual(session.reading.currentIndex, 1)
        XCTAssertTrue(transport.contexts.last?.contains("乙") == true)
        session.setReadingRate(1.75)
        XCTAssertEqual(session.readingRate, 1)
        session.pauseReadingManually()
        XCTAssertEqual(transport.playbackInterrupts, 1)
        XCTAssertEqual(session.reading.state, .pausedManually)
        transport.callbacks?.onAssistantTranscriptCompleted?("乙", false)
        session.resumeReadingPlayback()
        for _ in 0..<60 where transport.contexts.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(transport.contexts.count, 3)
        XCTAssertTrue(transport.contexts.last?.contains("乙") == true)
        session.jumpToReadingChunk(at: 2)
        for _ in 0..<60 where transport.contexts.count < 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(transport.contexts.last?.contains("丙") == true)
        session.jumpToReadingChunk(at: 1)
        transport.callbacks?.onUserTranscriptDelta?("u","等一下")
        XCTAssertEqual(session.reading.state, .pausedForChat)
        transport.callbacks?.onUserTurnCompleted?("u","接着读")
        XCTAssertEqual(session.reading.state, .reading)
        XCTAssertTrue(session.sendCallText("这是谁？"))
        XCTAssertEqual(session.reading.state, .pausedForChat)
        XCTAssertTrue(session.sendCallText("重念这段"))
        XCTAssertEqual(session.reading.currentIndex, 1)
        XCTAssertTrue(session.sendCallText("下一段"))
        XCTAssertEqual(session.reading.currentIndex, 2)
        XCTAssertTrue(session.sendCallText("跳过"))
        XCTAssertEqual(session.reading.state, .completed)
        XCTAssertTrue(session.sendCallText("别念了"))
        XCTAssertEqual(session.reading.state, .idle)
    }

    func testCascadedRingCaptureOwnsSpeechWhileDelegationCompletes() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: settings.defaults) {
            let asr = AppleStreamingASRService()
            asr.recognizeForTesting = { emit = $0 }
            return asr
        }
        ring.linkReady = { true }
        ring.setConnected(true)
        let transport = StubVoiceCallTransport()
        let session = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), asrFactory: { _ in StubVoiceASRService() },
            transportFactory: { transport })
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        for acting in [false, true] {
            transport.hasActiveDelegation = true
            session.phase = acting ? .acting : .thinking
            ring.receive(.start)
            ring.receive(.audio(1, [UInt8](repeating: 0x11, count: 220)))
            ring.receive(.release)
            for _ in 0..<100 where ring.phase != .transcribing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(ring.phase, .transcribing)
            XCTAssertEqual(transport.cancelCount, 0)
            transport.hasActiveDelegation = false
            transport.callbacks?.onAssistantTextDelta("前一轮结束。")
            transport.callbacks?.onAssistantTurnCompleted()
            XCTAssertEqual(session.phase, .hearing)
            let count = transport.submittedUtterances.count
            emit?("换到明天下午", true)
            for _ in 0..<30 where transport.submittedUtterances.count == count { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(transport.submittedUtterances.count, count + 1)
            XCTAssertEqual(transport.submittedUtterances.last, "换到明天下午")
        }
    }

    func testToolHangupWaitsForLateCascadedSpeechAndTail() async throws {
        let settings = makeIsolatedSettingsStore()
        settings.upsertTtsProfile(TtsEngineProfile(id: "bye", name: "Bye", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "tts", voiceId: "coral", speed: 1, instructions: "", streaming: true), apiKey: "test-only", activate: true)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        vm.conversationStore = store
        vm.reloadFromStore()
        let backend = StubCallAudioBackend()
        let transport = StubVoiceCallTransport()
        let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), ttsPlayer: IOSTTSPlayer(cloudSynthesizer: StubCallCloudTTS(), playbackBackend: backend),
            asrFactory: { _ in StubVoiceASRService() }, transportFactory: { transport }, postCallDigestEnabled: false)
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        let id = try XCTUnwrap(vm.currentConversationId?.toHexDashString())
        let epoch = try XCTUnwrap(session.toolEpoch(for: id))
        _ = session.endFromTool(conversationID: id, expectedEpoch: epoch, immediate: false)
        transport.callbacks?.onAssistantTextDelta("晚安，明天见。")
        transport.callbacks?.onAssistantTurnCompleted()
        for _ in 0..<100 where backend.playedCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(backend.playedCount, 1)
        // Hold the backend past both the idle grace and the former ten-second hard stop.
        try await Task.sleep(for: .milliseconds(10_150))
        XCTAssertTrue(session.isActive)
        backend.finishCurrent()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(session.isActive)
        for _ in 0..<30 where session.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isActive)
    }

    func testRingPausesCascadedReadingDuringChunkGap() async throws {
        let settings = makeIsolatedSettingsStore()
        settings.upsertTtsProfile(TtsEngineProfile(id: "read", name: "Read", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "tts", voiceId: "coral", speed: 1, instructions: "", streaming: true), apiKey: "test-only", activate: true)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let ring = IdeaRingDictation(defaults: settings.defaults)
        ring.linkReady = { true }
        ring.setConnected(true)
        let backend = StubCallAudioBackend()
        let session = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), ttsPlayer: IOSTTSPlayer(cloudSynthesizer: StubCallCloudTTS(), playbackBackend: backend),
            asrFactory: { _ in StubVoiceASRService() }, transportFactory: { StubVoiceCallTransport() })
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        XCTAssertTrue(session.sendCallText("朗读：\n" + String(repeating: "花开", count: 210) + "。\n\n第二段。"))
        var finished = 0
        for _ in 0..<150 {
            if backend.playedCount > finished { finished += 1; backend.finishCurrent() }
            if finished > 0 && session.phase == .listening { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(finished, 0)
        XCTAssertEqual(session.reading.state, .reading)
        XCTAssertEqual(session.phase, .listening)
        ring.receive(.start)
        XCTAssertEqual(session.reading.state, .pausedForChat)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(session.phase, .hearing)
        XCTAssertEqual(session.reading.currentIndex, 0)
        XCTAssertEqual(backend.playedCount, finished)
        ring.receive(.cancel)
    }

    func testReadingCascadedWaitsForAudioAndStopsAtLastChunk() async throws {
        let settings = makeIsolatedSettingsStore()
        let profile = TtsEngineProfile(id: "read", name: "Read", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "tts", voiceId: "coral", speed: 1.25, instructions: "", streaming: true)
        settings.upsertTtsProfile(profile, apiKey: "test-only", activate: true)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = StubVoiceCallTransport()
        let backend = StubCallAudioBackend()
        let cloud = RecordingMiniMaxCallTTS()
        let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), ttsPlayer: IOSTTSPlayer(cloudSynthesizer: cloud, playbackBackend: backend),
            asrFactory: { _ in StubVoiceASRService() }, transportFactory: { transport })
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        XCTAssertTrue(session.sendCallText("朗读：\n" + String(repeating: "花开", count: 210) + "。\n\n第二段。"))
        for _ in 0..<100 where backend.playedCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.reading.chunks.count, 2)
        XCTAssertEqual(session.reading.currentIndex, 0)
        XCTAssertTrue(transport.submittedUtterances.isEmpty)
        XCTAssertEqual(backend.playbackRate, 1.25)
        XCTAssertEqual(cloud.recordedRequests().first?.profile.speed, 1)
        session.toggleReadingPlayback()
        XCTAssertTrue(backend.isPaused)
        XCTAssertEqual(session.phase, .listening)
        session.setReadingRate(1.5)
        XCTAssertEqual(backend.playbackRate, 1.5)
        session.handleCommittedUserTranscript("继续念")
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertFalse(backend.isPaused)
        XCTAssertEqual(backend.playedCount, 1)
        session.pauseReadingManually()
        session.jumpToReadingChunk(at: 1)
        XCTAssertEqual(backend.lastInterruptFadeOutMs, 0)
        XCTAssertEqual(session.reading.currentIndex, 1)
        session.jumpToReadingChunk(at: 0)
        var finished = 1
        for _ in 0..<200 where session.reading.state != .completed {
            if backend.playedCount > finished {
                finished += 1
                backend.finishCurrent()
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.reading.state, .completed)
        XCTAssertTrue(cloud.recordedRequests().last?.text.contains("第二段") == true)
        XCTAssertEqual(backend.playbackRate, 1.5)
        XCTAssertTrue(cloud.recordedRequests().allSatisfy { $0.profile.speed == 1 })
    }

    func testReadingFindsPreviousDocument() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        for title in ["旧书.md", "新书.txt"] {
            let file = SelectedDocumentReadResult(fileName: title, fileType: "text", totalBytes: 12, bytesRead: 12,
                characterCount: 4, preview: "星光点点", isTruncated: false, note: nil)
            _ = vm.appendUserMessage(text: ChatViewModel.promptText(userText: "", selectedFilePreview: file), images: [])
        }
        let transport = StubVoiceCallTransport()
        transport.handlesFullDuplexAudio = true
        let session = VoiceCallSession(permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), transportFactory: { transport })
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        transport.callbacks?.onUserTurnCompleted?("u", "念一下我刚发的小说")
        for _ in 0..<60 where session.reading.state == .idle { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.reading.title, "新书")
        XCTAssertEqual(session.reading.current, "星光点点")
    }

    private func makeIsolatedSettingsStore() -> IOSSharedSettingsStore {
        let suite = "VoiceCallTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        var memory: [String: String] = [:]
        return IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { memory[$0] },
            storeCredential: { k, v in memory[k] = v; return true },
            deleteCredential: { k in memory.removeValue(forKey: k); return true }
        )
    }

    private func containsVoicePrompt(in messages: [UIMessage]) -> Bool {
        messages.contains { msg in
            msg.role == .system && msg.parts.contains { part in
                (part as? UIMessagePart.Text)?.text.contains("语音通话模式") == true
            }
        }
    }
}

// MARK: - Test Doubles

@MainActor
struct StubPermissionChecker: VoiceCallPermissionChecking {
    let granted: Bool
    let message: String?
    let needsSettings: Bool
    var denySpeech = false
    var onOpenSettings: (() -> Void)?

    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        if requireSpeechRecognition && denySpeech { return (false, nil, true) }
        return (granted, message, needsSettings)
    }

    func openAppSettings() { onOpenSettings?() }
}

@MainActor
private final class DeferredVoiceCallPermissionChecker: VoiceCallPermissionChecking {
    let requested = XCTestExpectation(description: "Microphone permission requested")
    var continuation: CheckedContinuation<(granted: Bool, message: String?, needsSettings: Bool), Never>?

    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            requested.fulfill()
        }
    }

    func openAppSettings() {}
}

@MainActor
final class StubVoiceAudioPipeline: VoiceAudioPipelineControlling {
    var currentRoute: VoiceAudioRoute = .speaker
    var supportsAutomaticBargeIn = true
    var isMuted = false
    var nearFieldMode: CompanionNearFieldMode = .off
    func setNearFieldMode(_ mode: CompanionNearFieldMode) { nearFieldMode = mode }
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInputLevelChanged: ((Float) -> Void)?
    var onSpeechActivityChanged: ((Bool) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onSessionInterrupted: ((Bool) -> Void)?

    var started = false
    var lastIsAgentSpeaking = false
    var lastAllowAutoBargeIn = false
    var readyCueCount = 0
    var resumeCount = 0
    var resumeError: Error?

    var onStart: (() throws -> Void)?
    func start() async throws {
        try onStart?()
        started = true
    }
    func stop() { started = false }
    func resumeAfterInterruption() async throws {
        resumeCount += 1
        if let resumeError {
            throw resumeError
        }
    }
    func setMuted(_ muted: Bool) { isMuted = muted }
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {
        lastIsAgentSpeaking = speaking
        lastAllowAutoBargeIn = allowAutoBargeIn
    }
    func toggleSpeakerOverride() {
        currentRoute = currentRoute == .speaker ? .receiver : .speaker
        onRouteChanged?(currentRoute)
    }
    func playReadyCue() { readyCueCount += 1 }
    func playSubtleThinkingCue() {}
}

@MainActor
final class StubVoiceASRService: VoiceASRServiceProtocol {
    var onFallbackToSystemRequested: ((String) -> Void)?
    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var startCount = 0
    var stopCount = 0
    var recordedSilenceFloors: [TimeInterval] = []
    var lastSilenceFloor: TimeInterval? { recordedSilenceFloors.last }

    func startListening(languageCode: String) { startCount += 1 }
    func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {}
    func notifySpeechActivity(_ isSpeaking: Bool) {}
    func commitNow() {}
    func stopListening() { stopCount += 1 }
    func setEndpointSilenceFloor(_ seconds: TimeInterval) { recordedSilenceFloors.append(seconds) }
}

@MainActor
final class StubVoiceCallTransport: VoiceCallTransport {
    var hasActiveDelegation = false
    var steers: [String] = []
    func steerActiveDelegation(_ instruction: String) -> Bool {
        steers.append(instruction)
        return true
    }
    let transportName = "stub"
    var handlesFullDuplexAudio = false
    var beforeInjection: (() async -> Void)?
    var playbackInterrupts = 0
    func interruptPlayback() { playbackInterrupts += 1 }
    var contexts: [String] = []
    var channels: [CodexRealtimeContextAppendChannel?] = []
    func injectRealtimeContext(_ text: String, channel: CodexRealtimeContextAppendChannel?) async {
        await beforeInjection?()
        contexts.append(text)
        channels.append(channel)
    }
    var callbacks: VoiceCallTransportCallbacks?
    var submittedUtterances: [String] = []
    var cancelCount = 0

    func attach(callbacks: VoiceCallTransportCallbacks) { self.callbacks = callbacks }
    func submitUserUtterance(_ text: String) async throws { submittedUtterances.append(text) }
    func cancelCurrentTurn() { cancelCount += 1 }
    func stop() {}
}

private final class StubCallCloudTTS: CloudTTSSynthesizing, @unchecked Sendable {
    func synthesize(text: String, profile: TtsEngineProfile, apiKey: String?, resolvedBaseUrl: String) async throws -> CloudTTSAudioChunk {
        CloudTTSAudioChunk(data: Data("audio:\(text)".utf8), formatHint: "mp3")
    }
}

private final class RecordingMiniMaxCallTTS: CloudTTSSynthesizing, @unchecked Sendable {
    struct Request: Sendable {
        let text: String
        let profile: TtsEngineProfile
        let apiKey: String?
        let baseUrl: String
    }

    private let lock = NSLock()
    private var requests: [Request] = []

    func recordedRequests() -> [Request] {
        lock.withLock { requests }
    }

    func synthesize(text: String, profile: TtsEngineProfile, apiKey: String?, resolvedBaseUrl: String) async throws -> CloudTTSAudioChunk {
        lock.withLock {
            requests.append(Request(text: text, profile: profile, apiKey: apiKey, baseUrl: resolvedBaseUrl))
        }
        return CloudTTSAudioChunk(data: Data("audio:\(text)".utf8), formatHint: "mp3")
    }
}

@MainActor
private final class StubCallAudioBackend: StreamingAudioPlaybackBackend {
    var playbackRate: Float = 1
    var isPaused = false
    func pause() { isPaused = true }
    func resume() -> Bool { isPaused = false; return true }

    var onFinishedChunk: (() -> Void)?
    var onOutputLevelChanged: ((Float) -> Void)?
    var lastInterruptFadeOutMs: Int?
    var playedCount = 0

    func play(audioData: Data) throws {
        playedCount += 1
    }
    func finishCurrent() {
        onFinishedChunk?()
    }
    func interrupt(fadeOutMs: Int) { lastInterruptFadeOutMs = fadeOutMs }
    func stopImmediately() { lastInterruptFadeOutMs = 0 }
}
