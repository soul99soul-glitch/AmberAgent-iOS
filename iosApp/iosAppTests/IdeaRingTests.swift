import AVFoundation
import CoreBluetooth
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IdeaRingTests: XCTestCase {
    private let payload = [UInt8](repeating: 0x11, count: 220)

    func testRingConnectionCallbacksAndTimeoutBoundaries() {
        typealias Stage = IdeaRingSession.State
        let session = IdeaRingSession.shared
        for selector in [
            #selector(CBCentralManagerDelegate.centralManager(_:didConnect:)),
            #selector(CBCentralManagerDelegate.centralManager(_:didFailToConnect:error:)),
            #selector(CBPeripheralDelegate.peripheral(_:didDiscoverServices:)),
            #selector(CBPeripheralDelegate.peripheral(_:didDiscoverCharacteristicsFor:error:)),
            #selector(CBPeripheralDelegate.peripheral(_:didUpdateNotificationStateFor:error:))
        ] {
            XCTAssertTrue(session.responds(to: selector), NSStringFromSelector(selector))
        }
        let stages: [Stage] = [.connecting, .services, .characteristics, .subscribing]
        XCTAssertEqual(Set(stages.compactMap { $0.timeoutMessage(reconnecting: false) }).count, 4)
        XCTAssertEqual(Stage.connecting.timeoutDuration, .seconds(35))
        for stage in [Stage.scanning, .services, .characteristics, .subscribing] {
            XCTAssertEqual(stage.timeoutDuration, .seconds(15))
        }
        XCTAssertNil(Stage.authorizing.timeoutMessage(reconnecting: false))
        XCTAssertNil(Stage.connecting.timeoutMessage(reconnecting: true))
        XCTAssertNotNil(Stage.services.timeoutMessage(reconnecting: true))
        XCTAssertNil(Stage.ready.timeoutMessage(reconnecting: false))
    }

    func testForegroundReconnectBacksOffOnlyForSavedActiveConnections() {
        var retry = IdeaRingSession.ReconnectBackoff()
        XCTAssertEqual((0..<4).map { _ in retry.allowBackgroundConnect() }, [true, true, true, false])
        retry.resetBackgroundAttempts()
        XCTAssertTrue(retry.allowBackgroundConnect())
        XCTAssertNil(retry.nextDelay(reconnecting: false, active: true, paused: false))
        XCTAssertNil(retry.nextDelay(reconnecting: true, active: false, paused: false))
        XCTAssertNil(retry.nextDelay(reconnecting: true, active: true, paused: true))
        for delay in [1, 2, 4, 8, 16, 16] {
            XCTAssertEqual(retry.nextDelay(reconnecting: true, active: true, paused: false), .seconds(delay))
        }
    }

    func testSelectedRingMatchesWithoutNameButNeverSwitchesToAnotherRing() {
        let selected = UUID()
        XCTAssertTrue(IdeaRingSession.matchesDevice(id: selected, name: nil, selectedID: selected))
        XCTAssertFalse(IdeaRingSession.matchesDevice(id: UUID(), name: "ideaRing", selectedID: selected))
        XCTAssertFalse(IdeaRingSession.matchesDevice(id: selected, name: nil, selectedID: nil))
        XCTAssertTrue(IdeaRingSession.matchesDevice(id: selected, name: "IdeaRing", selectedID: nil))
    }

    func testOnlyUniqueRingAudioCharacteristicCanSubscribe() {
        let service = CBMutableService(type: CBUUID(string: "BAE80001-4F05-4503-8E65-3AF1F7329D1F"), primary: true)
        let id = CBUUID(string: "BAE80011-4F05-4503-8E65-3AF1F7329D1F")
        let other = CBMutableCharacteristic(type: CBUUID(string: "2A19"), properties: .notify, value: nil, permissions: [])
        for properties in [CBCharacteristicProperties.notify, .indicate] {
            let audio = CBMutableCharacteristic(type: id, properties: properties, value: nil, permissions: [])
            service.characteristics = [other, audio]
            XCTAssertTrue(IdeaRingSession.audioChannel(in: service) === audio)
        }
        service.characteristics = [other]
        XCTAssertNil(IdeaRingSession.audioChannel(in: service))
        service.characteristics = [CBMutableCharacteristic(type: id, properties: .read, value: nil, permissions: .readable)]
        XCTAssertNil(IdeaRingSession.audioChannel(in: service))
        service.characteristics = [CBCharacteristicProperties.notify, .indicate].map {
            CBMutableCharacteristic(type: id, properties: $0, value: nil, permissions: [])
        }
        XCTAssertNil(IdeaRingSession.audioChannel(in: service))
    }

    func testBatteryLevelRequiresOneByteInRange() {
        for byte: UInt8 in [0, 50, 100] {
            XCTAssertEqual(IdeaRingSession.Battery.parse(Data([byte])), Int(byte))
        }
        for data: Data? in [nil, Data(), Data([101]), Data([255]), Data([50, 0])] {
            XCTAssertNil(IdeaRingSession.Battery.parse(data))
        }
    }

    func testRingBatteryNotificationsUpdateWithoutStandardService() {
        let battery = IdeaRingSession.Battery()
        XCTAssertTrue(battery.consumeRingLevel(Data([0, 0x2A, 0x12, 0, 0x64])))
        XCTAssertEqual(battery.percent, 100)
        XCTAssertTrue(battery.consumeRingLevel(Data([0, 0x2A, 0x12, 0, 0x63])))
        XCTAssertEqual(battery.percent, 99)
        for packet in [
            Data([0, 0x2A, 0x12, 0]), Data([0, 0x2A, 0x12, 0, 20, 0]),
            Data([0, 0x2A, 0x12, 1, 20]), Data([0, 0x2A, 0x13, 0, 20]),
            Data([0, 0x2A, 0x12, 0, 101])
        ] {
            XCTAssertFalse(battery.consumeRingLevel(packet))
            XCTAssertEqual(battery.percent, 99)
        }
        XCTAssertTrue(battery.consumeRingLevel(Data([0, 0x2A, 0x12, 0, 0])))
        XCTAssertEqual(battery.percent, 0)
        battery.clear()
        XCTAssertNil(battery.percent)
    }

    func testRingBatteryDoesNotConsumePressAudioOrRelease() {
        let battery = IdeaRingSession.Battery()
        let audio = [UInt8]([0, 9, 0x71, 8, 220, 0, 31, 1, 2, 3]) + payload
        for packet in [Data([0, 9, 0x61, 0, 0]), Data(audio), Data([0, 9, 0x71, 4]), Data([0, 9, 0x61, 0, 5])] {
            XCTAssertFalse(battery.consumeRingLevel(packet))
        }
        XCTAssertNil(battery.percent)
    }

    func testAudioRestoresReadyWithoutBatteryService() {
        typealias Ring = IdeaRingSession
        let service = CBMutableService(type: CBUUID(string: "BAE80001-4F05-4503-8E65-3AF1F7329D1F"), primary: true)
        let audio = CBMutableCharacteristic(type: CBUUID(string: "BAE80011-4F05-4503-8E65-3AF1F7329D1F"),
                                            properties: .notify, value: nil, permissions: [])
        let other = CBMutableCharacteristic(type: CBUUID(string: "2A19"), properties: .notify, value: nil, permissions: [])
        service.characteristics = [audio, other]
        XCTAssertNil(Ring.Battery.service(in: [service]))
        XCTAssertNil(Ring.Battery().select(in: service))
        XCTAssertEqual(Ring.restorationStep(state: .connected, hasService: true,
                                            hasAudio: Ring.audioChannel(in: service) != nil, notifying: true), .ready)
    }

    func testBatteryUpdatesRejectFailedReadsAndLateNotificationsAfterDisconnect() {
        let battery = IdeaRingSession.Battery()
        let service = CBMutableService(type: CBUUID(string: "180F"), primary: true)
        let level = CBMutableCharacteristic(type: CBUUID(string: "2A19"), properties: [.read, .notify],
                                             value: nil, permissions: .readable)
        XCTAssertTrue(IdeaRingSession.Battery.service(in: [service]) === service)
        XCTAssertNil(battery.select(in: service))
        service.characteristics = [level]
        XCTAssertTrue(battery.select(in: service) === level)
        XCTAssertNil(battery.percent)
        level.value = Data([85])
        battery.update(from: level, error: nil)
        XCTAssertEqual(battery.percent, 85)
        battery.update(from: level, error: NSError(domain: "test", code: 1))
        XCTAssertNil(battery.percent)
        level.value = Data([101])
        battery.update(from: level, error: nil)
        XCTAssertNil(battery.percent)
        for byte: UInt8 in [21, 20, 0] {
            level.value = Data([byte])
            battery.update(from: level, error: nil)
            XCTAssertEqual(battery.percent, Int(byte))
        }
        battery.clear()
        XCTAssertNil(battery.channel)
        battery.update(from: level, error: nil)
        XCTAssertNil(battery.percent)
    }

    func testHighNibbleFirstContinuousDecoderResetsAndClamps() throws {
        var decoder = IdeaRingADPCM()
        XCTAssertNil(decoder.decode(payload.dropLast()))
        XCTAssertEqual(try XCTUnwrap(decoder.decode(payload[...])).last, 440)
        XCTAssertEqual(decoder.decode(payload[...])?.first, 441)
        decoder = IdeaRingADPCM()
        let pcm = try XCTUnwrap(decoder.decode(([0x71] + [UInt8](repeating: 0x77, count: 219))[...]))
        XCTAssertEqual(pcm.count, 440)
        XCTAssertEqual(pcm.prefix(2), [11, 17])
        XCTAssertEqual(pcm.last, Int16.max)
        XCTAssertEqual(decoder.decode([UInt8](repeating: 0xff, count: 220)[...])?.last, Int16.min)
    }

    func testStreamingConversionDrainsAtUnityGain() throws {
        let converter = try XCTUnwrap(IdeaRingResampler())
        var output: [Float] = []
        let collect: (AVAudioPCMBuffer) -> Void = { buffer in
            XCTAssertEqual(buffer.format.sampleRate, 16000)
            XCTAssertEqual(buffer.format.channelCount, 1)
            guard let samples = buffer.floatChannelData?[0] else { return XCTFail("Expected Float32") }
            output += UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
        }
        for _ in 0..<2 { XCTAssertTrue(converter.feed(Array(repeating: 4096, count: 440), append: collect)) }
        XCTAssertTrue(converter.finish(append: collect))
        XCTAssertEqual(output.count, 1760)
        XCTAssertEqual(try XCTUnwrap(output.dropFirst(880).first), 0.125, accuracy: 0.001)
    }

    func testWireFramesWrapReorderAndTail() {
        XCTAssertEqual(IdeaRingFrame(Data([0, 9, 0x61, 0, 0])), .start)
        XCTAssertEqual(IdeaRingFrame(Data([0, 9, 0x61, 0, 5])), .cancel)
        XCTAssertEqual(IdeaRingFrame(Data([0, 0x2a, 0x12, 0, 100])), .idle)
        let frame = [UInt8]([0, 9, 0x71, 8, 220, 0, 31, 1, 2, 3]) + payload
        XCTAssertEqual(IdeaRingFrame(Data(frame)), .audio(0x0302011f, payload))
        XCTAssertEqual(IdeaRingFrame(Data(frame.dropLast())), .malformed)
        var bad = frame
        bad[5] = 1
        XCTAssertEqual(IdeaRingFrame(Data(bad)), .malformed)
        let take = IdeaRingTake(now: 0)
        XCTAssertEqual(take.accept(.audio(.max, payload), now: 0)?.count, 440)
        XCTAssertEqual(take.accept(.audio(.max, payload), now: 0.1), [])
        XCTAssertEqual(take.accept(.audio(1, payload), now: 0.2), [])
        XCTAssertEqual(take.accept(IdeaRingFrame(Data([0, 9, 0x71, 4])), now: 1), [])
        XCTAssertNil(take.seal(now: 1.49))
        XCTAssertEqual(take.accept(.audio(0, payload), now: 1.49)?.last, 1320)
        XCTAssertEqual(take.seal(now: 1.5), [])
        XCTAssertNil(take.seal(now: 1.6))
    }

    func testGapConflictAndBadFrameKeepValidAudioButCancellationAndEmptyNeverSeal() {
        for event in [IdeaRingFrame.audio(33, payload), .audio(31, payload.map { $0 + 1 }),
                      .malformed, .cancel, .audio(90, payload)] {
            let take = IdeaRingTake(now: 0)
            XCTAssertEqual(take.accept(.audio(31, payload), now: 0)?.count, 440)
            _ = take.accept(event, now: 0.1)
            _ = take.accept(.release, now: 0.2)
            let tail = take.seal(now: 1)
            switch event {
            case .cancel: XCTAssertNil(tail)
            case .audio(let seq, _) where seq != 31: XCTAssertEqual(tail?.count, 440)
            default: XCTAssertEqual(tail, [])
            }
        }
        let empty = IdeaRingTake(now: 0)
        XCTAssertNil(empty.accept(.release, now: 0.2))
        XCTAssertNil(empty.seal(now: 1))
        XCTAssertNil(IdeaRingTake(now: 0).seal(now: 6))
    }

    func testLateFirstAudioReorderingAndGapFlushOnSilence() {
        let take = IdeaRingTake(now: 0)
        XCTAssertEqual(take.deadline, 6)
        XCTAssertEqual(take.accept(.audio(51, payload), now: 2.798)?.count, 440)
        XCTAssertEqual(take.accept(.audio(53, payload), now: 6), [])
        XCTAssertEqual(take.accept(.audio(55, payload), now: 6.1), [])
        XCTAssertEqual(take.accept(.audio(54, payload), now: 6.2), [])
        XCTAssertEqual(take.accept(.audio(56, payload), now: 6.3)?.count, 4 * 440)
        XCTAssertEqual(take.accept(.audio(52, payload), now: 6.4), [])
        XCTAssertEqual(take.accept(.audio(58, payload), now: 7), [])
        XCTAssertNil(take.seal(now: 12.99))
        XCTAssertEqual(take.seal(now: 13)?.count, 440)
        XCTAssertNil(take.seal(now: 14))
        let stalled = IdeaRingTake(now: 0)
        _ = stalled.accept(.audio(42, payload), now: 0)
        XCTAssertEqual(stalled.accept(.release, now: 2.1), [])
        XCTAssertEqual(stalled.seal(now: 3), [])
        XCTAssertNil(IdeaRingTake(now: 0).accept(.audio(1, payload), now: 6))
    }

    func testImplicitStartGapBadPacketAndInterruptedLinkSubmitButCancelSuppressesTail() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: defaults) {
            let service = AppleStreamingASRService()
            service.recognizeForTesting = { emit = $0 }
            return service
        }
        var sent: [String] = []
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") },
                          apply: { text, send in XCTAssertTrue(send); sent.append(text) }))
        var ready = false
        ring.linkReady = { ready }
        ring.receive(.audio(30, payload))
        XCTAssertEqual(ring.phase, .idle)
        ready = true
        ring.setConnected(true)
        ring.receive(.audio(31, payload))
        XCTAssertEqual(ring.phase, .listening)
        ring.receive(IdeaRingFrame(Data([0, 9, 0x71, 3])))
        ring.receive(IdeaRingFrame(Data([0, 9, 0x71, 8, 220])))
        ring.receive(.audio(33, payload))
        XCTAssertEqual(ring.phase, .listening)
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ring.phase, .transcribing)
        emit?("第一句", true)
        ring.receive(.start)
        ring.receive(.audio(40, payload))
        ready = false
        ring.setConnected(false, interrupted: true)
        XCTAssertEqual(ring.phase, .transcribing)
        emit?("第二句", true)
        XCTAssertEqual(sent, ["第一句", "第二句"])
        ready = true
        ring.setConnected(true)
        ring.receive(.start)
        ring.receive(.audio(41, payload))
        ring.receive(.cancel)
        ring.receive(.audio(42, payload))
        XCTAssertEqual(ring.phase, .idle)
        ring.receive(.release)
        ring.receive(.audio(51, payload))
        XCTAssertEqual(ring.phase, .listening)
        ring.cancel()
        ring.receive(.audio(52, payload))
        XCTAssertEqual(ring.phase, .idle)
        XCTAssertEqual(sent.count, 2)
    }

    func testSlowFirstPacketAndMissingReleaseSendOnceAfterSilence() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: defaults) {
            let service = AppleStreamingASRService()
            service.recognizeForTesting = { emit = $0 }
            return service
        }
        var sent: [String] = []
        ring.linkReady = { true }
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") },
                          apply: { text, send in XCTAssertTrue(send); sent.append(text) }))
        ring.receive(.start)
        try await Task.sleep(for: .milliseconds(2798))
        XCTAssertEqual(ring.phase, .listening)
        XCTAssertNil(emit)
        ring.receive(.audio(51, payload))
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertEqual(ring.phase, .listening)
        ring.receive(.audio(53, payload))
        try await Task.sleep(for: .milliseconds(6200))
        XCTAssertEqual(ring.phase, .transcribing)
        ring.receive(.release)
        emit?("断流前的话", true)
        emit?("重复回调", true)
        XCTAssertEqual(sent, ["断流前的话"])
    }

    func testFinalOnlyImmediateSubmissionAndExplicitOptOut() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        var emit: ((String, Bool) -> Void)?
        let input = IdeaRingDictation(defaults: defaults) {
            let asr = AppleStreamingASRService()
            asr.recognizeForTesting = { emit = $0 }
            return asr
        }
        var connected = true
        input.linkReady = { connected }
        var draft = ""
        var sent: [String] = []
        var applied: [String] = []
        input.attach(.init(owner: UUID(), read: {
            .init(conversation: "original", text: draft)
        }, apply: { text, send in
            applied.append(text)
            if send { sent.append(text) }
        }))

        func release(cancel: Bool = false, disconnect: Bool = false) async throws {
            input.receive(.start)
            input.receive(.audio(31, payload))
            emit?("半句", false)
            input.receive(.release)
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(input.phase, .transcribing)
            let final = try XCTUnwrap(emit)
            if cancel { input.receive(.cancel) }
            if disconnect { connected = false; input.setConnected(false) }
            final("完整", true)
            final("重复", true)
        }

        XCTAssertTrue(input.autoSend)
        try await release()
        XCTAssertEqual(sent, ["完整"])
        XCTAssertEqual(input.phase, .idle)
        input.autoSend = false
        XCTAssertFalse(IdeaRingDictation(defaults: defaults).autoSend)
        draft = "旧稿"
        try await release()
        XCTAssertEqual(applied, ["完整", "旧稿\n完整"])
        XCTAssertEqual(sent, ["完整"])
        input.autoSend = true
        XCTAssertTrue(IdeaRingDictation(defaults: defaults).autoSend)
        try await release()
        XCTAssertEqual(sent, ["完整", "旧稿\n完整"])
        draft = ""
        try await release(cancel: true)
        try await release(disconnect: true)
        XCTAssertEqual(applied.count, 3)
        connected = true
        try await release()
        XCTAssertEqual(sent, ["完整", "旧稿\n完整", "完整"])
        XCTAssertEqual(applied.count, 4)
    }
}

extension IdeaRingTests {
    func testRemoteAutoSendRecoversFromBusyStateAndPreservesChangedDestinationOrAttachment() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: defaults) {
            let service = AppleStreamingASRService()
            service.recognizeForTesting = { emit = $0 }
            return service
        }
        ring.autoSend = true
        ring.linkReady = { true }
        var target = IdeaRingDictation.SendTarget(destination: .init(role: nil, workItemId: nil))
        var block: IdeaRingDictation.DraftOnly?
        var sends: [String] = []
        var drafts: [String] = []
        ring.attach(.init(owner: UUID(), read: {
            .init(conversation: "", text: "  ", target: target, draftOnly: block)
        }, apply: { text, send in
            if send { sends.append(text) } else { drafts.append(text) }
        }))
        func release(_ text: String, beforeFinal: () -> Void = {}) async throws {
            ring.receive(.start)
            ring.receive(.audio(33, payload))
            ring.receive(.release)
            try await Task.sleep(for: .milliseconds(600))
            beforeFinal()
            emit?(text, true)
            XCTAssertEqual(ring.phase, .idle)
        }

        for role in [MacGatewayEndpointRole.cloud, .mac] {
            target = .init(destination: .init(role: role, workItemId: nil))
            block = .remoteBusy
            try await release(role.rawValue) { block = nil }
        }
        XCTAssertEqual(sends, ["cloud", "mac"])
        try await release("切换") { target = .init(destination: .init(role: .cloud, workItemId: nil)) }
        block = .attachments
        try await release("带附件")
        block = .composing
        try await release("组字中")
        block = .remoteBusy
        try await release("忙碌")
        XCTAssertEqual(drafts, ["  切换", "  带附件", "  组字中", "  忙碌"])
        XCTAssertEqual(sends.count, 2)
        block = nil
        target = .init(destination: .init(role: .cloud, workItemId: nil), cloudScope: "main")
        try await release("收到回执") {
            target = .init(destination: .init(role: .cloud, workItemId: "active"), cloudScope: "main")
        }
        try await release("任务结束") {
            target = .init(destination: .init(role: .cloud, workItemId: nil), cloudScope: "main")
        }
        XCTAssertEqual(sends, ["cloud", "mac", "收到回执", "任务结束"])
    }

    func testCloudMainTaskChangesKeepTheSameRingTargetButExplicitFollowupsDoNot() {
        func target(_ task: String?, scope: String? = "main", gateway: String = "gateway",
                    reply: MacGatewayMessageOriginRef? = nil) -> IdeaRingDictation.SendTarget {
            .init(destination: .init(role: .cloud, workItemId: task),
                  gatewayID: gateway, cloudScope: scope, reply: reply)
        }
        let original = target(nil)
        XCTAssertEqual(original, target("received"))
        XCTAssertEqual(target("finished"), target("received"))
        let mac = IdeaRingDictation.SendTarget(destination: .init(role: .mac, workItemId: "first"))
        XCTAssertNotEqual(mac, .init(destination: .init(role: .mac, workItemId: "second")))
        XCTAssertNotEqual(original, target(nil, scope: "different"))
        XCTAssertNotEqual(original, target(nil, gateway: "other"))
        XCTAssertNotEqual(original, target(nil, reply: .init(conversationId: "main", originLedgerId: "a", eventId: "b")))
        XCTAssertNotEqual(target("first", scope: nil), target("second", scope: nil))
        XCTAssertNotEqual(target("first", scope: nil), target(nil, scope: nil))
    }

    func testRingSendsIntoLocalConversationAndQueuesLiveFollowup() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        defer {
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: base)
        }
        let settings = SettingsStore(userDefaults: defaults)
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let store = IOSConversationStore(baseDirectory: base)
        await store.newConversation()
        let model = ChatViewModel(settingsStore: settings, sharedSettings: shared, autoGenerateResponses: false,
                                  steerQueueStore: IOSSteerQueueStore(directoryURL: base))
        model.conversationStore = store
        model.reloadFromStore()
        let chat = ChatView(settingsStore: settings, sharedSettings: shared, viewModel: model)
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: defaults) {
            let service = AppleStreamingASRService()
            service.recognizeForTesting = { emit = $0 }
            return service
        }
        ring.linkReady = { true }
        ring.attach(IdeaRingChatBinding.composer(chat: chat, router: RouterPath(), owner: UUID(),
                                                  conversation: chat.currentConversationIdString ?? ""))
        func dictate(_ text: String) async throws {
            ring.receive(.start)
            ring.receive(.audio(1, payload))
            ring.receive(.release)
            try await Task.sleep(for: .milliseconds(600))
            let callback = try XCTUnwrap(emit)
            callback(text, true)
            callback(text, true)
        }
        model.inputText = "旧稿"
        try await dictate("第一句")
        XCTAssertEqual(model.messages.filter { $0.role == .user }.map { $0.toText() }, ["旧稿\n第一句"])
        XCTAssertTrue(model.inputText.isEmpty)
        model.generationActiveOverrideForTesting = { _ in true }
        try await dictate("继续搜索")
        XCTAssertEqual(model.steerQueue.map(\.text), ["继续搜索"])
        XCTAssertTrue(model.inputText.isEmpty)
        model.retryMutationRunId = "retry"
        try await dictate("被拦截")
        XCTAssertEqual(model.inputText, "被拦截")
        XCTAssertEqual(model.steerQueue.count, 1)
    }

    func testEmptyPressAndReplacingTranscribingTakeNeverSubmitOldText() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: defaults) {
            let service = AppleStreamingASRService()
            service.recognizeForTesting = { emit = $0 }
            return service
        }
        ring.autoSend = true
        ring.linkReady = { true }
        var sent: [String] = []
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") },
                          apply: { text, send in XCTAssertTrue(send); sent.append(text) }))
        ring.receive(.start)
        ring.receive(.release)
        XCTAssertEqual(ring.phase, .idle)
        XCTAssertNil(ring.error)
        ring.receive(.start)
        ring.receive(.audio(42, payload))
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        let oldFinal = try XCTUnwrap(emit)
        XCTAssertEqual(ring.phase, .transcribing)
        ring.receive(.start)
        ring.receive(.audio(43, payload))
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        oldFinal("旧句", true)
        XCTAssertTrue(sent.isEmpty)
        emit?("新句", true)
        XCTAssertEqual(ring.phase, .idle)
        XCTAssertEqual(sent, ["新句"])
    }

    func testCallBargeInSubmissionDisconnectAndChatHandback() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings)
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: defaults) {
            let service = AppleStreamingASRService()
            service.recognizeForTesting = { emit = $0 }
            return service
        }
        ring.linkReady = { true }
        ring.autoSend = false
        var drafts: [String] = []
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") },
                          apply: { text, send in XCTAssertFalse(send); drafts.append(text) }))
        let microphone = StubVoiceAudioPipeline()
        let phoneASR = StubVoiceASRService()
        let transport = StubVoiceCallTransport()
        let call = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: microphone, asrFactory: { _ in phoneASR }, transportFactory: { transport })
        defer { call.endCall() }
        ring.setConnected(true)
        ring.receive(.start)
        await call.startCall(viewModel: model, sharedSettings: settings)
        XCTAssertEqual(ring.phase, .idle)
        XCTAssertTrue(microphone.isMuted)
        XCTAssertEqual(phoneASR.startCount, 0)
        call.updateInterruptMode(.pushToTalk)
        XCTAssertFalse(call.usesPhonePushToTalk)
        call.beginPushToTalk()
        XCTAssertTrue(microphone.isMuted)
        call.updateInterruptMode(.auto)
        transport.callbacks?.onHostNotice?("切换提示")
        ring.receive(.start)
        XCTAssertEqual(ring.phase, .listening)
        XCTAssertEqual(call.phase, .hearing)
        XCTAssertEqual(transport.cancelCount, 0)
        ring.receive(.cancel)
        transport.callbacks?.onAssistantTextDelta("正在播报")
        XCTAssertEqual(call.phase, .speaking)
        ring.receive(.start)
        XCTAssertEqual(call.phase, .hearing)
        XCTAssertEqual(transport.cancelCount, 1)
        ring.receive(.audio(31, payload))
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        emit?("改成明天下午", true)
        for _ in 0..<20 where transport.submittedUtterances.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(transport.submittedUtterances, ["改成明天下午"])
        XCTAssertEqual(call.turnCount, 1)
        ring.receive(.start)
        ring.receive(.audio(31, payload))
        ring.setConnected(false)
        emit?("断连迟到", true)
        XCTAssertFalse(microphone.isMuted)
        XCTAssertGreaterThan(phoneASR.startCount, 0)
        XCTAssertEqual(call.phase, .listening)
        XCTAssertTrue(drafts.isEmpty)
        call.toggleMute()
        ring.setConnected(true)
        ring.receive(.start)
        XCTAssertEqual(ring.phase, .idle)
        ring.setConnected(false)
        XCTAssertTrue(microphone.isMuted)
        ring.setConnected(true)
        call.endCall()
        ring.receive(.start)
        ring.receive(.audio(55, payload))
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        emit?("回到聊天", true)
        XCTAssertEqual(drafts, ["回到聊天"])
    }

    func testRealtimeTextFallbackUsesCurrentCallWithoutChatDraft() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings)
        model.inputText = "旧草稿"
        var emit: ((String, Bool) -> Void)?
        let ring = IdeaRingDictation(defaults: defaults) {
            let service = AppleStreamingASRService()
            service.recognizeForTesting = { emit = $0 }
            return service
        }
        ring.linkReady = { true }
        let transport = StubVoiceCallTransport()
        transport.handlesFullDuplexAudio = true
        let call = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            transportFactory: { transport })
        defer { call.endCall() }
        await call.startCall(viewModel: model, sharedSettings: settings)
        ring.setConnected(true)
        ring.receive(.start)
        ring.receive(.audio(9, payload))
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        emit?("请继续说", true)
        for _ in 0..<20 where transport.submittedUtterances.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(transport.submittedUtterances, ["请继续说"])
        XCTAssertEqual(call.turnCount, 1)
        XCTAssertEqual(model.inputText, "旧草稿")
    }

    func testLiveStreamsOnlyRingPCMAndFlushesBufferedAudioAcrossGap() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings)
        let socket = MockGeminiLiveSocket()
        socket.acknowledgeSetupImmediately = true
        let audio = MockGeminiLiveAudioEngine()
        let live = GeminiLiveVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "test", baseUrl: "https://example.test/gemini")
        }, delegationExecutor: MockGeminiDelegationExecutor(), instructions: "Amber",
           webSocketFactory: { socket }, audioEngine: audio)
        let ring = IdeaRingDictation(defaults: defaults)
        ring.linkReady = { true }
        let call = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            transportFactory: { live })
        await call.startCall(viewModel: model, sharedSettings: settings)
        defer { call.endCall() }
        ring.setConnected(true)
        XCTAssertTrue(audio.muted)
        audio.onMicPCM16kChunk?(Data([1, 2]), 1)
        func inputs() -> [[String: Any]] {
            socket.sentObjects.compactMap { $0["realtimeInput"] as? [String: Any] }
        }
        ring.receive(.start)
        ring.receive(.audio(31, payload))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(inputs().count, 1)
        let first = try XCTUnwrap(inputs().first?["audio"] as? [String: Any])
        XCTAssertEqual(first["mimeType"] as? String, "audio/pcm;rate=16000")
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "第一句", "finished": true]]])
        XCTAssertEqual(call.turnCount, 0)
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        let frames = inputs().compactMap { ($0["audio"] as? [String: Any])?["data"] as? String }
        XCTAssertEqual(frames.compactMap { Data(base64Encoded: $0) }.reduce(0) { $0 + $1.count }, 880 * 2)
        XCTAssertEqual(inputs().last?["audioStreamEnd"] as? Bool, true)
        XCTAssertEqual(call.turnCount, 1)
        socket.emitJSON(["serverContent": ["turnComplete": true]])
        let frame: [String: Any] = ["serverContent": ["modelTurn": ["parts": [
            ["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": Data([1, 2]).base64EncodedString()]]
        ]]]]
        socket.emitJSON(frame)
        socket.emitJSON(["serverContent": ["turnComplete": true]])
        let before = audio.flushCount
        ring.receive(.start)
        XCTAssertEqual(audio.flushCount, before + 1, "Queued PCM can outlive the server turn")
        XCTAssertEqual(call.phase, .hearing)
        let played = audio.enqueuedPCM.count
        socket.emitJSON(frame)
        XCTAssertEqual(audio.enqueuedPCM.count, played)
        ring.receive(.audio(45, payload))
        ring.receive(.audio(47, payload))
        socket.emitJSON(["serverContent": ["inputTranscription": ["text": "残句", "finished": true]]])
        socket.emitJSON(["serverContent": ["interrupted": true]])
        XCTAssertEqual(call.phase, .hearing)
        socket.emitJSON(["serverContent": ["turnComplete": true]])
        XCTAssertEqual(call.phase, .hearing)
        XCTAssertEqual(call.turnCount, 1)
        ring.receive(.release)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(inputs().filter { $0["audioStreamEnd"] != nil }.count, 2)
        let allFrames = inputs().compactMap { ($0["audio"] as? [String: Any])?["data"] as? String }
        XCTAssertEqual(allFrames.compactMap { Data(base64Encoded: $0) }.reduce(0) { $0 + $1.count }, 3 * 880 * 2)
        XCTAssertEqual(call.turnCount, 2)
        XCTAssertEqual(call.phase, .thinking)
        socket.emitJSON(["serverContent": ["turnComplete": true]])
        for _ in 0..<20 where call.phase != .listening { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(call.phase, .listening)
        socket.emitJSON(["serverContent": ["outputTranscription": ["text": "前一轮未完的字幕"]]])
        XCTAssertEqual(call.phase, .speaking)
        ring.receive(.start)
        socket.emitJSON(["serverContent": ["interrupted": true]])
        XCTAssertEqual(call.phase, .hearing)
        XCTAssertEqual(model.messages.filter { $0.role == .assistant && $0.toText().contains("前一轮未完的字幕") }.count, 1)
        ring.receive(.audio(48, payload))
        ring.receive(.cancel)
        XCTAssertEqual(inputs().filter { $0["audioStreamEnd"] != nil }.count, 2)
        XCTAssertEqual(call.turnCount, 2)
        XCTAssertEqual(call.phase, .listening)
        ring.receive(.start)
        ring.receive(.audio(50, payload))
        ring.receive(.audio(52, payload))
        live.setInputMuted(false) // Transport rejected the buffered tail.
        ring.setConnected(false, interrupted: true)
        XCTAssertNil(ring.error, "Transport cancellation must not become a converter failure")
        XCTAssertEqual(ring.phase, .idle)
        ring.setConnected(false)
        XCTAssertFalse(audio.muted)
    }
}

extension IdeaRingTests {
    func testRestorationResumesOnlyMissingStepsAndScanningIsManualForegroundOnly() {
        typealias Ring = IdeaRingSession
        XCTAssertTrue(Ring.shared.responds(to: #selector(CBCentralManagerDelegate.centralManager(_:willRestoreState:))))
        XCTAssertEqual(Ring.restorationStep(state: .connecting, hasService: false, hasAudio: false, notifying: false), .pending)
        XCTAssertEqual(Ring.restorationStep(state: .disconnected, hasService: true, hasAudio: true, notifying: true), .connect)
        XCTAssertEqual(Ring.restorationStep(state: .connected, hasService: false, hasAudio: false, notifying: false), .services)
        XCTAssertEqual(Ring.restorationStep(state: .connected, hasService: true, hasAudio: false, notifying: false), .characteristics)
        XCTAssertEqual(Ring.restorationStep(state: .connected, hasService: true, hasAudio: true, notifying: false), .subscribe)
        XCTAssertEqual(Ring.restorationStep(state: .connected, hasService: true, hasAudio: true, notifying: true), .ready)
        XCTAssertTrue(Ring.linkReady(stage: .ready, poweredOn: true, connected: true, notifying: true))
        XCTAssertFalse(Ring.linkReady(stage: .ready, poweredOn: true, connected: true, notifying: false))
        XCTAssertTrue(Ring.canScan(manual: true, applicationState: .active))
        XCTAssertFalse(Ring.canScan(manual: false, applicationState: .active))
        XCTAssertFalse(Ring.canScan(manual: true, applicationState: .background))
        XCTAssertFalse(Ring.canScan(manual: false, applicationState: .background))
        XCTAssertFalse(Ring.canResume(savedID: UUID(), paused: true))
        XCTAssertFalse(Ring.canResume(savedID: nil, paused: false))
        XCTAssertTrue(Ring.canResume(savedID: UUID(), paused: false))
        XCTAssertTrue((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("bluetooth-central") == true)
    }

    func testBackgroundWithoutComposerUsesMainConversationPreservesDraftAndBalancesTime() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        defer {
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: base)
        }
        let store = IOSConversationStore(baseDirectory: base)
        await store.newConversation()
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: IOSSharedSettingsStore(userDefaults: defaults), autoGenerateResponses: false,
            steerQueueStore: IOSSteerQueueStore(directoryURL: base))
        model.conversationStore = store
        model.inputText = "原草稿"
        var results: [Bool] = []
        let gateway = MacGatewayStore(defaults: defaults)
        let delivery = IdeaRingDelivery(gateway: gateway, defaults: defaults, modelProvider: { model },
                                         notify: { results.append($0) })
        var emit: ((String, Bool) -> Void)?
        var begins = 0
        var ends: [Int] = []
        var expire: (@MainActor @Sendable () -> Void)?
        var background = true
        let ring = IdeaRingDictation(defaults: defaults, delivery: delivery, isBackground: { background },
            makeBackgroundTime: {
                IdeaRingBackgroundTime(begin: { _, handler in
                    begins += 1
                    expire = handler
                    return UIBackgroundTaskIdentifier(rawValue: begins)
                }, end: { ends.append($0.rawValue) })
            }) {
                let service = AppleStreamingASRService()
                service.recognizeForTesting = { emit = $0 }
                return service
            }
        ring.linkReady = { true }
        func finish(_ text: String) async throws {
            let count = results.count
            ring.receive(.audio(42, payload))
            ring.receive(.release)
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(ring.phase, .transcribing)
            emit?(text, true)
            for _ in 0..<100 where results.count == count { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await finish("锁屏消息")
        XCTAssertEqual(results, [true])
        XCTAssertEqual(model.messages.last?.toText(), "锁屏消息")
        XCTAssertEqual(model.inputText, "原草稿")
        ring.autoSend = false
        try await finish("只存草稿")
        XCTAssertEqual(model.inputText, "原草稿\n只存草稿")
        ring.autoSend = true
        gateway.composerExecutionTarget = .mac
        try await finish("未连接的 Mac")
        XCTAssertEqual(results, [true, false, false])
        XCTAssertEqual(model.inputText, "原草稿\n只存草稿\n未连接的 Mac")
        XCTAssertEqual(model.messages.last?.toText(), "锁屏消息")
        background = false
        let owner = UUID()
        ring.attach(.init(owner: owner, read: { .init(conversation: "chat", text: "") },
                          apply: { _, _ in XCTFail("Should hand off to the app") }))
        ring.receive(.start)
        XCTAssertEqual(begins, 3)
        background = true
        ring.enteredBackground()
        ring.detach(owner, enteringBackground: true)
        XCTAssertEqual(ring.phase, .listening)
        gateway.composerExecutionTarget = .local
        try await finish("中途锁屏")
        XCTAssertEqual(model.messages.last?.toText(), "中途锁屏")
        ring.receive(.start)
        expire?()
        expire?()
        XCTAssertEqual(ring.phase, .idle)
        ring.receive(.start)
        ring.setConnected(false)
        XCTAssertEqual(ring.phase, .idle)
        XCTAssertEqual(begins, 6)
        XCTAssertEqual(ends, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(results, [true, false, false, true])

        let locked = MacGatewayStore(defaults: defaults, isApplicationInBackground: { true })
        let cold = IdeaRingDelivery(gateway: locked, defaults: defaults, modelProvider: { model },
                                    notify: { results.append($0) })
        cold.submit("锁屏草稿", autoSend: false, time: IdeaRingBackgroundTime(begin: { _, _ in .invalid }))
        for _ in 0..<100 where results.count == 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(results, [true, false, false, true, false])
        let relaunched = IdeaRingDelivery(gateway: gateway, defaults: defaults)
        let original = model.inputText
        relaunched.restorePendingDraft(in: model)
        relaunched.restorePendingDraft(in: model)
        XCTAssertEqual(model.inputText, original + "\n锁屏草稿")
    }

    func testRingReceiptRequiresAuthorizationAndContainsOnlyStatus() async throws {
        let center = WakeNotificationCenter()
        let service = IOSLocalNotificationService(center: center, watchNotificationDefaults: nil)
        center.permission = .notDetermined
        await service.notifyIdeaRing(sent: true)
        XCTAssertEqual(center.addCount, 0)
        center.permission = .allowed
        await service.notifyIdeaRing(sent: true)
        await service.notifyIdeaRing(sent: false)
        XCTAssertEqual(Set(center.requests.values.map(\.body)), ["已发送给 Amber", "已存入草稿"])
        XCTAssertTrue(center.requests.values.allSatisfy { $0.userInfo.isEmpty && !$0.playsSound })
    }
}

extension IdeaRingTests {
    func testBluetoothColdLaunchRoutesToSavedCloudHostWithoutAViewOrLocalModel() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let gateway = MacGatewayStore(defaults: defaults)
        let client = MacGatewayClient(addrs: ["cloud.example"], port: 443, fingerprint: "fp", token: "test",
            transport: { request, _ in
                let url = try XCTUnwrap(request.url)
                guard url.path == "/v2/dialogue/messages" else { throw URLError(.unsupportedURL) }
                let body = try JSONDecoder().decode(MacGatewayCloudDialogueInputRequest.self, from: XCTUnwrap(request.httpBody))
                XCTAssertEqual(body.text, "后台消息")
                XCTAssertEqual(body.turnContext, "单轮口播偏好")
                let receipt = MacGatewayCloudDialogueReceipt(eventId: "ring", requestId: body.requestId,
                    topicId: "main", workItemIds: [], state: .received, replayed: false, conversationId: body.conversationId)
                return (try JSONEncoder().encode(receipt), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200,
                    httpVersion: nil, headerFields: nil)))
            })
        gateway.configureForTesting(connection: .init(gatewayId: "test", name: "Cloud", addrs: ["cloud.example"],
            port: 443, fingerprint: "fp", deviceId: "device"), client: client)
        defer { gateway.stopCloudDialoguePolling() }
        gateway.isCloudMainDialogueSelected = true
        IdeaRingDelivery(gateway: gateway, defaults: defaults).rememberHost()
        gateway.isCloudMainDialogueSelected = false
        var accepted: Bool?
        let delivery = IdeaRingDelivery(gateway: gateway, defaults: defaults, modelProvider: { nil }, notify: { accepted = $0 })
        delivery.restoreHost()
        RingReadout.$submission.withValue(.init(id: UUID(), hint: "单轮口播偏好")) {
            delivery.submit("后台消息", autoSend: true, time: IdeaRingBackgroundTime(begin: { _, _ in .invalid }))
        }
        for _ in 0..<100 where accepted == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(accepted, true)
        XCTAssertEqual(gateway.cloudDialogueSubmissions.first?.receipt?.eventId, "ring")
    }
}

extension IdeaRingTests {
    func testCallInputPriorityPersistsSwitchesLiveAndLeavesChatAlone() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: shared)
        let mic = StubVoiceAudioPipeline()
        mic.currentRoute = .bluetooth
        let asr = StubVoiceASRService()
        let ring = IdeaRingDictation(defaults: defaults)
        ring.linkReady = { true }
        ring.setConnected(true)
        XCTAssertEqual(ring.callInputPriority, .ring)
        let call = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: mic, asrFactory: { _ in asr }, transportFactory: { StubVoiceCallTransport() })
        await call.startCall(viewModel: model, sharedSettings: shared)
        XCTAssertTrue(mic.isMuted)
        ring.receive(.start)
        XCTAssertTrue(ring.inCall)
        ring.callInputPriority = .headphones
        XCTAssertEqual(IdeaRingDictation(defaults: defaults).callInputPriority, .headphones)
        XCTAssertFalse(mic.isMuted)
        XCTAssertGreaterThan(asr.startCount, 0)
        let starts = asr.startCount
        ring.setConnected(false, interrupted: true)
        ring.setConnected(true)
        XCTAssertEqual(asr.startCount, starts, "A ring reconnect must not restart the headset's current utterance")
        XCTAssertEqual(ring.phase, .idle)
        ring.receive(.start)
        ring.receive(.audio(1, payload))
        XCTAssertEqual(ring.phase, .idle)
        ring.receive(.release)
        call.updateInterruptMode(.pushToTalk)
        XCTAssertFalse(call.usesPhonePushToTalk)
        XCTAssertFalse(mic.isMuted)
        let handsFreeStarts = asr.startCount
        ring.setConnected(false, interrupted: true)
        XCTAssertFalse(mic.isMuted)
        ring.setConnected(true)
        XCTAssertEqual(asr.startCount, handsFreeStarts)
        ring.callInputPriority = .ring
        XCTAssertFalse(mic.lastAllowAutoBargeIn)
        ring.callInputPriority = .headphones
        XCTAssertTrue(mic.lastAllowAutoBargeIn)
        mic.onRouteChanged?(.receiver)
        XCTAssertTrue(mic.isMuted)
        ring.receive(.start)
        XCTAssertTrue(ring.inCall)
        mic.onRouteChanged?(.headphones)
        XCTAssertEqual(ring.phase, .idle)
        XCTAssertFalse(mic.isMuted)
        call.toggleMute()
        mic.onRouteChanged?(.speaker)
        mic.onRouteChanged?(.bluetooth)
        XCTAssertTrue(mic.isMuted)
        call.toggleMute()
        XCTAssertFalse(mic.isMuted)
        call.endCall()
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") }, apply: { _, _ in }))
        ring.receive(.start)
        XCTAssertFalse(ring.inCall)
        XCTAssertEqual(ring.phase, .listening)
        ring.cancel()
    }

    func testLiveHeadsetAndRingNeverCaptureTogether() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: shared)
        let socket = MockGeminiLiveSocket()
        socket.acknowledgeSetupImmediately = true
        let audio = MockGeminiLiveAudioEngine()
        let live = GeminiLiveVoiceTransport(configurationProvider: {
            .init(providerId: "test", providerName: "test", apiKey: "test", baseUrl: "https://example.test/gemini")
        }, delegationExecutor: MockGeminiDelegationExecutor(), instructions: "Amber",
           webSocketFactory: { socket }, audioEngine: audio)
        let ring = IdeaRingDictation(defaults: defaults)
        ring.callInputPriority = .headphones
        ring.linkReady = { true }
        ring.setConnected(true)
        let call = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            transportFactory: { live })
        await call.startCall(viewModel: model, sharedSettings: shared)
        defer { call.endCall() }
        XCTAssertTrue(audio.muted)
        ring.receive(.start)
        ring.receive(.audio(1, payload))
        XCTAssertTrue(ring.inCall)
        audio.onRouteChanged?(.bluetooth)
        XCTAssertEqual(ring.phase, .idle)
        XCTAssertFalse(audio.muted)
        XCTAssertFalse(live.acceptsRingAudio)
        ring.receive(.audio(2, payload))
        XCTAssertEqual(ring.phase, .idle)
        audio.onRouteChanged?(.speaker)
        XCTAssertTrue(audio.muted)
        ring.receive(.audio(3, payload))
        XCTAssertEqual(ring.phase, .idle)
        ring.receive(.start)
        XCTAssertTrue(ring.inCall)
        call.toggleMute()
        audio.onRouteChanged?(.headphones)
        XCTAssertTrue(audio.muted)
        XCTAssertEqual(ring.phase, .idle)
        call.toggleMute()
        XCTAssertFalse(audio.muted)
        ring.callInputPriority = .ring
        XCTAssertTrue(audio.muted)
        XCTAssertTrue(live.acceptsRingAudio)
    }
}

extension IdeaRingTests {
    func testLiveUSBHeadsetAndHardwareFormatRecovery() throws {
        typealias Engine = AVAudioEngineGeminiLiveAudioEngine
        XCTAssertEqual(Engine.route(for: [.usbAudio], fallback: .speaker), .headphones)
        XCTAssertEqual(Engine.route(for: [.bluetoothHFP], fallback: .speaker), .bluetooth)
        XCTAssertEqual(Engine.route(for: [.builtInReceiver], fallback: .speaker), .receiver)
        let mic = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let hfp = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        XCTAssertFalse(Engine.needsRecovery(running: true, installed: mic, current: mic))
        XCTAssertTrue(Engine.needsRecovery(running: false, installed: mic, current: mic))
        XCTAssertTrue(Engine.needsRecovery(running: true, installed: mic, current: hfp))
    }

    func testColdMacRestoresOverStaleCloudSelectionAndRefreshesCapabilities() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        defer {
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = IOSConversationStore(baseDirectory: dir)
        await store.newConversation()
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        model.conversationStore = store
        let gateway = MacGatewayStore(defaults: defaults, isApplicationForeground: { false })
        let client = MacGatewayClient(addrs: ["cloud.example"], port: 443, fingerprint: "fp", token: "test",
            transport: { request, _ in
                let url = try XCTUnwrap(request.url)
                let data: Data
                switch url.path {
                case "/v2/devices/capabilities":
                    data = Data(#"[{"deviceId":"mac","deviceName":"Mac","platform":"macos","protocol":"device-tool/1","appVersion":"1","tools":["mac_run_task"],"consent":{},"live":true,"updatedAtMs":100}]"#.utf8)
                case "/v2/devices/mac/calls":
                    let args = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
                    XCTAssertEqual(args?["tool"] as? String, "mac_run_task")
                    let arguments = try XCTUnwrap(args?["arguments"] as? [String: String])
                    XCTAssertEqual(arguments["task"], "测试")
                    XCTAssertEqual(arguments["turnContext"], "单轮口播偏好")
                    data = Data(#"{"callId":"ring-mac","status":"completed","result":{"output":"ok"}}"#.utf8)
                default: throw URLError(.unsupportedURL)
                }
                return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            })
        gateway.configureForTesting(connection: .init(gatewayId: "test", name: "Cloud", addrs: ["cloud.example"],
            port: 443, fingerprint: "fp", deviceId: "device"), client: client)
        var accepted: Bool?
        let delivery = IdeaRingDelivery(gateway: gateway, defaults: defaults, modelProvider: { model }, notify: { accepted = $0 })
        gateway.composerExecutionTarget = .mac
        delivery.rememberHost()
        gateway.isCloudMainDialogueSelected = true
        gateway.composerExecutionTarget = .local
        delivery.restoreHost()
        XCTAssertNil(gateway.onlineCloudMacDevice)
        RingReadout.$submission.withValue(.init(id: UUID(), hint: "单轮口播偏好")) {
            delivery.submit("测试", autoSend: true, time: IdeaRingBackgroundTime(begin: { _, _ in .invalid }))
        }
        for _ in 0..<100 where accepted == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(accepted, true)
        XCTAssertEqual(gateway.onlineCloudMacDevice?.deviceId, "mac")
        XCTAssertTrue(gateway.cloudDialogueSubmissions.isEmpty)
    }

    func testNonVisibleMainQuestionBlocksOnlyPendingGateAndQueuesFollowupInOwner() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        defer {
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = IOSConversationStore(baseDirectory: dir)
        await store.newConversation()
        let main = try XCTUnwrap(store.currentConversationID)
        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "原问题")])
        await store.newConversation()
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false,
                                  steerQueueStore: IOSSteerQueueStore(directoryURL: dir))
        model.conversationStore = store
        model.inputText = "正在编辑"
        let state = model.runRegistry.current(for: main).state
        state.pendingAskUser = .init(id: "ask", question: "选择", options: [])
        let blocked = await model.sendRingMessage("待确认", to: main)
        XCTAssertFalse(blocked)
        state.pendingAskUser = nil
        model.generationActiveOverrideForTesting = { $0 == main }
        let accepted = await model.sendRingMessage("补充", to: main)
        XCTAssertTrue(accepted)
        XCTAssertEqual(state.steerQueue.map(\.text), ["补充"])
        XCTAssertTrue(model.currentRun.state.steerQueue.isEmpty)
        XCTAssertEqual(model.inputText, "正在编辑")
    }
}

extension IdeaRingTests {
    func testRingSpeechMatrixPersonaAndPrivacyPrecedeVoiceClip() {
        typealias Policy = RingSpeechPolicy
        for headphones in [false, true] {
            for background in [false, true] {
                XCTAssertEqual(Policy.output(.off, headphones: headphones, background: background), .silent)
                XCTAssertEqual(Policy.output(.full, headphones: headphones, background: background),
                               headphones || background ? .full : .silent)
                XCTAssertEqual(Policy.output(.privacy, headphones: headphones, background: background),
                               headphones ? .full : (background ? .notice : .silent))
            }
            XCTAssertEqual(Policy.personal(.headphones, headphones: headphones), headphones)
            XCTAssertTrue(Policy.personal(.always, headphones: headphones))
            XCTAssertFalse(Policy.personal(.neutral, headphones: headphones))
        }
        let clip = VoiceClip(url: URL.temporaryDirectory.appending(path: "clip.m4a"), seconds: 1, transcript: "私密语音")
        XCTAssertEqual(Policy.content(output: .notice, text: "私密正文", clip: clip), .text(Policy.notice))
        XCTAssertEqual(Policy.content(output: .full, text: "字幕", clip: clip), .voice(clip))
        XCTAssertNil(Policy.content(output: .silent, text: "字幕", clip: clip))
        let clean = Policy.speech("第一句。\n```swift\nsecretCode()\n```\n| 甲 | 乙 |\n| --- | --- |\n| secretTable | 1 |\nhttps://example.org/averylongprivateaddress。\n" + String(repeating: "后文很长", count: 80))
        XCTAssertFalse(clean.contains("secret"))
        XCTAssertFalse(clean.contains("https"))
        XCTAssertTrue(clean.hasPrefix("第一句。"))
        XCTAssertTrue(clean.hasSuffix(String(repeating: "后文很长", count: 80)))
    }

    func testRingSpeechPreservesLongRepliesAndBoundsExceptionalInput() {
        let reply = String(repeating: "走过小桥，沿河边慢慢散步。", count: 160) + "最后就到家了。"
        let speech = RingSpeechPolicy.speech(reply)
        XCTAssertEqual(speech.count, reply.count)
        XCTAssertTrue(speech.hasSuffix("最后就到家了。"))
        var chunker = StreamingSentenceChunker()
        let chunks = chunker.append(speech) + chunker.finish()
        XCTAssertTrue(chunks.joined() == reply)

        let exceptional = RingSpeechPolicy.speech("开头。" + String(repeating: "长", count: 12_000))
        XCTAssertGreaterThan(exceptional.count, reply.count)
        XCTAssertLessThanOrEqual(exceptional.count, 6_000)
        XCTAssertTrue(exceptional.hasSuffix(RingSpeechPolicy.ending))
    }

    func testRingReadoutBindsOnlyMatchingMessageAndNewPressInvalidatesIt() throws {
        let readout = RingReadout.shared
        readout.newPress()
        defer { readout.newPress() }
        let user = UIMessage.companion.user(prompt: "短句")
        let other = UIMessage.companion.user(prompt: "短句")
        let turn = RingReadout.Turn(id: try XCTUnwrap(readout.turn(background: true)).id, hint: "情景提示")
        RingReadout.$submission.withValue(turn) { readout.trackLocal(user) }
        XCTAssertEqual(readout.hint(for: user), "情景提示")
        XCTAssertNil(readout.hint(for: other))
        readout.newPress()
        XCTAssertNil(readout.hint(for: user))
        RingReadout.$submission.withValue(turn) { readout.trackLocal(other) }
        XCTAssertNil(readout.hint(for: other))
    }

    func testPlaybackActionsUseLocalPlayerAndArePreemptedByRingAndCall() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try WAVAudioEncoder.encodeMono16BitPCM(samples: [Int16](repeating: 0, count: 48_000)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let media = AgentMediaPlayback(foreground: { false })
        defer { media.stop() }
        func invoke(_ action: String, _ address: String? = nil) throws -> [String: Any] {
            var input = ["action": action, "title": "测试"]
            input["url"] = address
            let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(media.execute(json).utf8)) as? [String: Any])
        }
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "data:audio/mp3;base64,123", "https://a:b@example.org/a.mp3"] {
            XCTAssertEqual(try invoke("play", bad)["error"] as? String, "invalid_url")
        }
        for video in ["https://youtu.be/01234567890", "https://example.org/video.mp4"] {
            XCTAssertEqual(try invoke("play", video)["error"] as? String, "foreground_required")
        }
        XCTAssertEqual(try invoke("status")["status"] as? String, "stopped")
        XCTAssertNil(try invoke("play", url.absoluteString)["error"])
        let player = try XCTUnwrap(media.player)
        for _ in 0..<100 where player.rate == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(player.rate, 0)
        XCTAssertEqual(try invoke("pause")["status"] as? String, "paused")
        XCTAssertNil(try invoke("resume")["error"])
        XCTAssertTrue(player === media.player)
        let ring = IdeaRingDictation()
        ring.linkReady = { true }
        ring.attach(.init(owner: UUID(), read: { .init(conversation: "chat", text: "") }, apply: { _, _ in }))
        let readout = RingReadout.shared
        readout.newPress()
        let original = readout.isBackground
        readout.isBackground = { true }
        defer { readout.isBackground = original; readout.newPress() }
        let user = UIMessage.companion.user(prompt: "本轮")
        let reply = IOSChatForegroundFixtures.assistantMessage(parts: [
            try VoiceClip(url: url, seconds: 3, transcript: "语音条").part()
        ])
        RingReadout.$submission.withValue(readout.turn(background: true)) { readout.trackLocal(user) }
        XCTAssertTrue(readout.isWaitingInBackground)
        XCTAssertNil(try invoke("resume")["error"])
        readout.completed([user, reply], baseline: [user])
        XCTAssertFalse(readout.isAnnouncing)
        XCTAssertFalse(media.paused)

        readout.newPress()
        RingReadout.$submission.withValue(readout.turn(background: false)) { readout.trackLocal(user) }
        let envelope = amberMailboxMessage(envelopeId: "item", authorThreadId: "/root/child", type: "FINAL_ANSWER", payload: "ok")
        readout.completed([user, envelope, reply], baseline: [user])
        XCTAssertTrue(readout.isAnnouncing)
        XCTAssertTrue(media.paused)
        XCTAssertTrue(readout.isWaitingInBackground)
        for _ in 0..<100 where readout.isWaitingInBackground { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(readout.isWaitingInBackground)
        XCTAssertTrue(readout.isAnnouncing)
        ring.receive(.start)
        XCTAssertFalse(readout.isAnnouncing)
        XCTAssertTrue(media.paused)
        XCTAssertEqual(try invoke("resume")["error"] as? String, "audio_busy")
        let blocked = ChatAudioPlayback()
        var failures = 0
        blocked.onFailure = { failures += 1 }
        blocked.toggle(url: url, fallbackDuration: 3)
        XCTAssertEqual(failures, 1)
        XCTAssertFalse(blocked.isPlaying)
        blocked.stop()
        ring.cancel()
        XCTAssertNil(try invoke("resume")["error"])
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let settings = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), sharedSettings: settings)
        let call = VoiceCallSession(ideaRing: ring,
            permissionChecker: StubPermissionChecker(granted: true, message: nil, needsSettings: false),
            audioPipeline: StubVoiceAudioPipeline(), asrFactory: { _ in StubVoiceASRService() },
            transportFactory: { StubVoiceCallTransport() })
        await call.startCall(viewModel: model, sharedSettings: settings)
        XCTAssertTrue(media.paused)
        XCTAssertEqual(try invoke("resume")["error"] as? String, "audio_busy")
        call.endCall()
        XCTAssertEqual(try invoke("stop")["status"] as? String, "stopped")
        XCTAssertNil(media.player)
        XCTAssertEqual(try invoke("resume")["error"] as? String, "no_media")
        let message = IOSChatForegroundFixtures.assistantMessage(parts: [
            UIMessagePart.Text(text: "[演示](https://example.org/movie.mp4)", metadata: nil)
        ])
        XCTAssertEqual(MediaPlaybackTool.recent([message], type: "video"), "https://example.org/movie.mp4")
        XCTAssertNil(MediaPlaybackTool.recent([message], type: "audio"))
    }

    func testPlaybackFollowsPlayerAndControlsManualCards() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try WAVAudioEncoder.encodeMono16BitPCM(samples: [Int16](repeating: 0, count: 48_000)).write(to: url)
        let media = AgentMediaPlayback(foreground: { true })
        let card = ChatAudioPlayback()
        defer { media.stop(); card.stop(); try? FileManager.default.removeItem(at: url) }
        func invoke(_ action: String, _ address: String? = nil) throws -> [String: Any] {
            var input = ["action": action]
            input["url"] = address
            let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(media.execute(json).utf8)) as? [String: Any])
        }
        for page in ["https://example.org/watch.html", "https://www.bilibili.com/video/BV1"] {
            XCTAssertEqual(try invoke("play", page)["error"] as? String, "unsupported_webpage")
        }
        let request = try JSONDecoder().decode(MediaPlaybackTool.Request.self, from: Data(#"{"action":"play"}"#.utf8))
        XCTAssertFalse(try XCTUnwrap(MediaPlaybackTool.source("https://cdn.example.org/stream?id=1", request: request)).video)
        for action in ["pause", "stop"] {
            card.toggle(url: url, fallbackDuration: 3)
            XCTAssertTrue(card.isPlaying)
            XCTAssertEqual(try invoke(action)["target"] as? String, "card")
            XCTAssertFalse(card.isPlaying)
        }
        XCTAssertNil(try invoke("play", url.absoluteString)["error"])
        let player = try XCTUnwrap(media.player)
        for _ in 0..<100 where player.rate == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(player.rate, 0)
        player.pause()
        for _ in 0..<20 where !media.paused { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try invoke("status")["status"] as? String, "paused")
        XCTAssertNil(try invoke("resume")["error"])
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: player.currentItem)
        for _ in 0..<20 where !media.paused { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try invoke("status")["status"] as? String, "ended")
        XCTAssertFalse(AppAudioFocus.shared.release(player))
    }

    func testLockScreenFetchesScopedVoiceOnlyCompletionAndRelayWithoutVisibleChat() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let store = MacGatewayStore(defaults: defaults)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "test", token: "test",
            transport: { request, _ in
                let url = try XCTUnwrap(request.url)
                let data: Data
                switch url.path {
                case "/v2/dialogue/events":
                    XCTAssertTrue(url.query?.contains("conversationId=chat") == true)
                    XCTAssertTrue(url.query?.contains("after=42") == true)
                    var event = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(
                        #"{"seq":43,"id":"reply","kind":"task_result","role":"assistant","text":"","outcome":"completed","conversationId":"chat","topicId":"topic","workItemId":"work","causedByRequestId":"request"}"#.utf8))
                    event.voiceMessage = .init(version: "voice-msg-v1", transcript: "测试", estimatedDurationSeconds: nil,
                                               maxDurationSeconds: 60, audioAttachmentId: nil, pureVoice: true)
                    data = try JSONEncoder().encode(MacGatewayCloudDialogueEventsPage(items: [event], nextCursor: 43))
                case "/v2/devices/calls/call":
                    data = try JSONEncoder().encode(CrossDeviceCallResponse(callId: "call", status: "ok",
                        result: .object(["summary": .string("测试")])))
                default: throw URLError(.unsupportedURL)
                }
                return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            })
        store.configureForTesting(connection: .init(gatewayId: "g", name: "Cloud", addrs: ["example.invalid"],
            port: 443, fingerprint: "test", deviceId: "self"), client: client)
        let readout = RingReadout.shared
        let original = readout.isBackground
        readout.isBackground = { true }
        defer { readout.isBackground = original; readout.newPress() }
        for relay in [false, true] {
            readout.newPress()
            RingReadout.$submission.withValue(readout.turn(background: true)) {
                if relay {
                    readout.trackRelay(.success(.init(callId: "call", status: "pending")), on: store)
                } else {
                    readout.track(.success(.init(eventId: "input", requestId: "request", topicId: "topic",
                        workItemIds: ["work"], state: .received, replayed: false, conversationId: "chat", observedSeq: 42)), on: store)
                }
            }
            for _ in 0..<100 where !readout.isAnnouncing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(readout.isAnnouncing)
            readout.newPress()
            XCTAssertFalse(readout.isWaitingInBackground)
            XCTAssertFalse(readout.isAnnouncing)
        }
    }

    func testBackgroundTextReadoutStartsWithoutChangingMixableSession() async throws {
        let readout = RingReadout.shared
        let original = readout.isBackground
        readout.newPress()
        readout.isBackground = { true }
        defer { readout.newPress(); readout.isBackground = original }
        let user = UIMessage.companion.user(prompt: "本轮")
        RingReadout.$submission.withValue(readout.turn(background: true)) { readout.trackLocal(user) }
        XCTAssertTrue(readout.isWaitingInBackground)
        let keepAlive = BackgroundAudioKeepAlive.shared
        keepAlive.setRingWaiting(true)
        for _ in 0..<150 where !keepAlive.isActive { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(keepAlive.isActive)
        let session = AVAudioSession.sharedInstance()
        XCTAssertEqual(session.mode, .default)
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
        let reply = IOSChatForegroundFixtures.assistantMessage(parts: [UIMessagePart.Text(text: "现在开始播放第一句话，随后还会有第二句话。", metadata: nil)])
        readout.completed([user, reply], baseline: [user])
        // The system TTS didStart callback ends the wait. Registration alone is insufficient.
        for _ in 0..<300 where readout.isWaitingInBackground { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(readout.isWaitingInBackground)
        XCTAssertTrue(readout.isAnnouncing)
        XCTAssertEqual(session.mode, .default)
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
    }

    func testForegroundVoiceReadoutAndReplayReturnGenerationToMixableAudio() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try WAVAudioEncoder.encodeMono16BitPCM(samples: [Int16](repeating: 0, count: 48_000)).write(to: url)
        let keepAlive = BackgroundAudioKeepAlive.shared
        let agent = AgentMediaPlayback(foreground: { true })
        let readout = RingReadout.shared
        let original = readout.isBackground
        readout.isBackground = { false }
        defer {
            readout.newPress()
            readout.isBackground = original
            agent.stop()
            keepAlive.stop()
            try? FileManager.default.removeItem(at: url)
        }
        let user = UIMessage.companion.user(prompt: "测试")
        let voice = try VoiceClip(url: url, seconds: 3, transcript: "测试").part()
        let reply = IOSChatForegroundFixtures.assistantMessage(parts: [voice])
        keepAlive.start()
        enum Source { case readout, replay, speech }
        for source in [Source.readout, .replay, .speech] {
            for _ in 0..<150 where !keepAlive.isActive { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(keepAlive.isActive)
            if source == .replay {
                _ = agent.execute(#"{"action":"play","media_type":"voice"}"#, messages: [reply])
                XCTAssertNotNil(agent.source)
            } else {
                readout.withVoiceReply { readout.trackLocal(user) }
                if source == .speech {
                    // An unavailable local clip falls back to reading its transcript.
                    let missing = VoiceClip(url: url.appendingPathExtension("missing"), seconds: 3, transcript: "请稍等，现在正在朗读语音内容。")
                    readout.voiceSent(missing, replyingTo: user)
                } else {
                    readout.completed([user, reply], baseline: [user])
                }
                XCTAssertTrue(readout.isAnnouncing)
            }
            let session = AVAudioSession.sharedInstance()
            if source == .speech {
                for _ in 0..<150 where session.mode != .spokenAudio { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(session.mode, .spokenAudio)
                XCTAssertTrue(session.categoryOptions.contains(.duckOthers))
            } else {
                for _ in 0..<100 where session.categoryOptions.contains(.mixWithOthers) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
            }
            if source == .replay { agent.stop() } else { readout.stop() }
            for _ in 0..<150 where !keepAlive.isActive { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(keepAlive.isActive)
            XCTAssertEqual(session.mode, .default)
            XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers), "source=\(source)")
            XCTAssertFalse(session.categoryOptions.contains(.duckOthers))
        }
    }

    func testFreshVoiceReplyPlaysOnForegroundSpeakerOnlyOnce() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try WAVAudioEncoder.encodeMono16BitPCM(samples: [Int16](repeating: 0, count: 48_000)).write(to: url)
        let readout = RingReadout.shared
        let original = readout.isBackground
        defer { readout.newPress(); readout.isBackground = original; try? FileManager.default.removeItem(at: url) }
        readout.isBackground = { false }
        readout.newPress()
        let user = UIMessage.companion.user(prompt: "测试")
        let voice = try VoiceClip(url: url, seconds: 3, transcript: "测试").part()
        let reply = IOSChatForegroundFixtures.assistantMessage(parts: [voice])
        RingReadout.$submission.withValue(readout.turn(background: false)) { readout.trackLocal(user) }
        readout.completed([user, reply], baseline: [user])
        XCTAssertTrue(readout.isAnnouncing)
        readout.stop()
        readout.completed([user, reply], baseline: [user])
        XCTAssertFalse(readout.isAnnouncing)
    }

    func testTypedReplyNeverReadsPlainTextOrLateVoiceFromPreviousTurn() throws {
        let readout = RingReadout.shared
        let original = readout.isBackground
        defer { readout.newPress(); readout.isBackground = original }
        readout.isBackground = { true }
        let first = UIMessage.companion.user(prompt: "第一轮")
        let second = UIMessage.companion.user(prompt: "第二轮")
        readout.withVoiceReply { readout.trackLocal(first) }
        readout.withVoiceReply { readout.trackLocal(second) }
        XCTAssertFalse(readout.isWaitingInBackground)
        let clip = VoiceClip(url: URL.temporaryDirectory.appending(path: "old.caf"), seconds: 1, transcript: "迟到")
        readout.voiceSent(clip, replyingTo: first)
        XCTAssertFalse(readout.isAnnouncing)
        readout.completed([second, UIMessage.companion.assistant(prompt: "文字")], baseline: [second])
        XCTAssertFalse(readout.isAnnouncing)
        readout.withVoiceReply { readout.trackLocal(second) }
        readout.newPress()
        readout.voiceSent(clip, replyingTo: second)
        XCTAssertFalse(readout.isAnnouncing)
    }

    func testUnlockBeforeReplySilencesBackgroundTurn() throws {
        let readout = RingReadout.shared
        let original = readout.isBackground
        readout.newPress()
        defer { readout.isBackground = original; readout.newPress() }
        let user = UIMessage.companion.user(prompt: "本轮")
        let turn = try XCTUnwrap(readout.turn(background: true))
        RingReadout.$submission.withValue(turn) { readout.trackLocal(user) }
        readout.isBackground = { false }
        let reply = IOSChatForegroundFixtures.assistantMessage(parts: [UIMessagePart.Text(text: "ok", metadata: nil)])
        readout.completed([user, reply], baseline: [user])
        XCTAssertFalse(readout.isAnnouncing)
    }

    func testTypedCloudReplyWaitsThroughIntermediateTextForVoice() throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let store = MacGatewayStore(defaults: defaults)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "test", token: "test",
                                      transport: { _, _ in throw URLError(.unsupportedURL) })
        store.configureForTesting(connection: .init(gatewayId: "g", name: "Cloud", addrs: ["example.invalid"],
                                                    port: 443, fingerprint: "test", deviceId: "self"), client: client)
        let readout = RingReadout.shared
        defer { readout.newPress() }
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "input", requestId: "request", topicId: "topic",
                                                     workItemIds: ["work"], state: .received, replayed: false)
        let text = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(
            #"{"seq":1,"id":"text","kind":"assistant_reply","role":"assistant","text":"第一段回复","topicId":"topic","workItemId":"work","causedByRequestId":"request"}"#.utf8))
        var voice = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(
            #"{"seq":2,"id":"voice","kind":"task_result","outcome":"completed","role":"assistant","text":"最后回复","topicId":"topic","workItemId":"work","causedByRequestId":"request"}"#.utf8))
        readout.withVoiceReply { readout.track(.success(receipt), on: store) }
        readout.receive(text, on: store)
        XCTAssertFalse(readout.isAnnouncing)
        XCTAssertFalse(readout.isWaitingInBackground)
        voice.voiceMessage = .init(version: "voice-msg-v1", transcript: "晚安", estimatedDurationSeconds: nil,
                                   maxDurationSeconds: 60, audioAttachmentId: nil, pureVoice: true)
        readout.receive(voice, on: store)
        XCTAssertTrue(readout.isAnnouncing)
        readout.stop()
        readout.receive(voice, on: store)
        XCTAssertFalse(readout.isAnnouncing)
    }

    func testRemoteReadoutRequiresMatchingRequestAndIgnoresOldTaskEvents() throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let store = MacGatewayStore(defaults: defaults)
        let client = MacGatewayClient(addrs: ["example.invalid"], port: 443, fingerprint: "test", token: "test",
                                      transport: { _, _ in throw URLError(.unsupportedURL) })
        store.configureForTesting(connection: .init(gatewayId: "g", name: "Cloud", addrs: ["example.invalid"],
                                                    port: 443, fingerprint: "test", deviceId: "self"), client: client)
        let readout = RingReadout.shared
        readout.newPress()
        let original = readout.isBackground
        readout.isBackground = { true }
        defer { readout.isBackground = original; readout.newPress() }
        let receipt = MacGatewayCloudDialogueReceipt(eventId: "input", requestId: "request", topicId: "topic",
                                                     workItemIds: ["work"], state: .received, replayed: false)
        var event = try JSONDecoder().decode(MacGatewayCloudDialogueEvent.self, from: Data(
            #"{"seq":1,"id":"event","kind":"assistant_reply","role":"assistant","text":"结果","topicId":"topic","workItemId":"work"}"#.utf8))
        store.cloudDialogueEvents = [event]
        RingReadout.$submission.withValue(readout.turn(background: true)) { readout.track(.success(receipt), on: store) }
        XCTAssertFalse(readout.isAnnouncing)
        XCTAssertTrue(readout.isWaitingInBackground)
        readout.endWait()
        XCTAssertFalse(readout.isWaitingInBackground)
        event.causedByRequestId = "other"
        readout.receive(event, on: store)
        XCTAssertFalse(readout.isAnnouncing)
        event.causedByRequestId = receipt.requestId
        readout.receive(event, on: store)
        XCTAssertTrue(readout.isAnnouncing)
        readout.stop()
        readout.receive(event, on: store)
        XCTAssertFalse(readout.isAnnouncing)
    }
}
