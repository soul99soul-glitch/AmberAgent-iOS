import XCTest
import Observation
import Shared
@testable import iosApp

@MainActor
final class ChatTimelineUpdatesTests: ChatNativeTimelineReplayTestCase {
    func testOnlyMountedPlainTextDeltasBypassStructureAndEverySignalIsDelivered() {
        let channel = ChatTimelineUpdates()
        let id = KotlinUuid.companion.random()
        let initial = makeAssistantMessage(id: id, text: "hello", finished: false)
        var delivered: [Int] = []
        let subscription = channel.signals.sink { delivered.append($0.revision) }
        defer { subscription.cancel() }
        var consumed = 0
        let owner = UUID()
        channel.attach(owner: owner) { _, _ in consumed += 1; return true }
        XCTAssertTrue(channel.publish(.init(revision: 1, reason: .streamDelta), messages: [initial]))
        let next = makeAssistantMessage(id: id, text: "hello again", finished: false)
        XCTAssertFalse(channel.publish(.init(revision: 2, reason: .streamDelta), messages: [next]))
        XCTAssertEqual(consumed, 1)
        XCTAssertTrue(channel.publish(.init(revision: 3, reason: .toolResultAppended), messages: [next]))
        channel.detach(owner: owner)
        XCTAssertTrue(channel.publish(.init(revision: 4, reason: .streamDelta), messages: [next]))
        XCTAssertEqual(delivered, [1, 2, 3, 4])
    }

    func testFirstVisibleTextAndChangedHistoryRequireStructuralPublication() {
        let channel = ChatTimelineUpdates()
        let id = KotlinUuid.companion.random()
        let oldHistory = makeAssistantMessage(text: "old history", finished: true)
        let empty = makeAssistantMessage(id: id, text: "", finished: false)
        channel.publish(.init(revision: 1, reason: .streamDelta), messages: [oldHistory, empty])
        channel.attach(owner: UUID()) { _, _ in true }
        let visible = makeAssistantMessage(id: id, text: "first", finished: false)
        XCTAssertTrue(channel.publish(.init(revision: 2, reason: .streamDelta), messages: [oldHistory, visible]))
        let editedHistory = makeAssistantMessage(id: oldHistory.id, text: "edited history", finished: true)
        let next = makeAssistantMessage(id: id, text: "first next", finished: false)
        XCTAssertTrue(channel.publish(.init(revision: 3, reason: .streamDelta), messages: [editedHistory, next]))
        XCTAssertTrue(channel.structuralMessages.first === editedHistory)
    }

    func testProvisionalPublicationSkipsHistoryOnlyForOneVerifiedTailMutation() {
        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        let state = viewModel.currentRun.state
        let user = makeUserMessage("continue")
        state.messages = longConversation(turns: 120) + [user]
        viewModel.bumpMessageRevision(reason: .initialLoad)
        let slot = ChatAsyncTaskSlot(
            conversationId: state.conversationId, inputDigest: "test",
            anchorUserMessageId: ChatMessageProjector.messageId(for: user), phoneControlUserInitiated: false,
            providerSetting: IOSChatForegroundFixtures.makeProviderSetting(),
            params: IOSChatForegroundFixtures.makeParams(toolNames: []), toolExposureBridge: nil,
            recipeCatalogSnapshot: nil, baselineMessages: state.messages
        )
        viewModel.currentRun.registerSlot(slot)
        let projection = ChatKernelProjection(bindings: viewModel.makeGenerationBindings(state: state, taskSlot: slot))
        let timeline = viewModel.timelineUpdates
        timeline.attach(owner: UUID()) { _, _ in true }
        let tailID = KotlinUuid.companion.random()
        projection.publishProvisionalAssistant(makeAssistantMessage(id: tailID, text: "first", finished: false))
        let structuralRevision = viewModel.timelineStructuralSignal.revision

        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        defer {
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
        }
        projection.publishProvisionalAssistant(makeAssistantMessage(id: tailID, text: "first next", finished: false))
        XCTAssertEqual(viewModel.timelineStructuralSignal.revision, structuralRevision)
        XCTAssertEqual(ChatRenderProbe.counts["tail-fastpath:verified-tail-mutation"]?.values.reduce(0, +), 1)

        // A historical replacement between publications must invalidate the proof even with the same count and tail ID.
        let edited = makeAssistantMessage(id: state.messages[0].id, text: "edited history", finished: true)
        state.messages[0] = edited
        projection.publishProvisionalAssistant(makeAssistantMessage(id: tailID, text: "first next again", finished: false))
        XCTAssertGreaterThan(viewModel.timelineStructuralSignal.revision, structuralRevision)
        XCTAssertTrue(timeline.structuralMessages.first === edited)
        XCTAssertEqual(ChatRenderProbe.counts["tail-fastpath:verified-tail-mutation"]?.values.reduce(0, +), 1)
    }

    func testChunkMembershipSurvivesPrependingHistory() {
        let messages = (0..<35).map { makeAssistantMessage(text: "row \($0)", finished: true) }
        let short = NativeTimelineProjector.build(messages: messages, event: .conversationLoaded, startIndex: 23)
        let expanded = NativeTimelineProjector.build(messages: messages, event: .conversationLoaded, startIndex: 3)
        func membership(_ projection: NativeTimelineProjection) -> [String: String] {
            Dictionary(uniqueKeysWithValues: NativeTimelineChunk.group(projection.entries).flatMap { chunk in
                chunk.entries.map { ($0.id, chunk.id) }
            })
        }
        let decorations = NativeTimelineProjector.build(messages: messages, event: .conversationLoaded,
            isRecognizingImages: true,
            contextCompactState: .init(status: .compacting, summary: "pending", updatedAt: Date()))
        let decorationChunks = NativeTimelineChunk.group(decorations.entries)
        XCTAssertEqual(Set(decorationChunks.map(\.id)).count, decorationChunks.count)
        let original = membership(short), larger = membership(expanded)
        for (row, chunk) in original { XCTAssertEqual(larger[row], chunk) }
        XCTAssertEqual(Set(NativeTimelineChunk.group(expanded.entries).map(\.id)).count,
                       NativeTimelineChunk.group(expanded.entries).count)
    }

    func testContextSnapshotDoesNotSubscribeToStreamingMessageMutations() {
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            autoGenerateResponses: false
        )
        let id = KotlinUuid.companion.random()
        viewModel.messages = [makeAssistantMessage(id: id, text: "hello", finished: false)]
        viewModel.bumpMessageRevision(reason: .initialLoad)

        nonisolated(unsafe) var didChangeOnStreamDelta = false
        _ = withObservationTracking {
            viewModel.contextSnapshot
        } onChange: {
            didChangeOnStreamDelta = true
        }

        viewModel.messages = [makeAssistantMessage(id: id, text: "hello world", finished: false)]
        viewModel.bumpMessageRevision(reason: .streamDelta)
        XCTAssertFalse(
            didChangeOnStreamDelta,
            "contextSnapshot must not subscribe ChatContextControl to per-delta state.messages writes"
        )

        nonisolated(unsafe) var didChangeOnStreamClosed = false
        _ = withObservationTracking {
            viewModel.contextSnapshot
        } onChange: {
            didChangeOnStreamClosed = true
        }
        viewModel.messages = [makeAssistantMessage(id: id, text: "hello world!", finished: true)]
        viewModel.bumpMessageRevision(reason: .assistantStreamClosed)
        XCTAssertTrue(didChangeOnStreamClosed)
    }

    func testOnlyOffscreenTailDefersDuringUserScroll() {
        XCTAssertFalse(NativeTimelineStreamingDeferralPolicy.shouldDeferLiveTailRender(
            messageID: "tail",
            isUserScrollingOrDecelerating: true,
            isFarFromBottom: true,
            visibility: ChatSwiftUIStreamingTailVisibilityState(messageID: "tail", isVisible: true)
        ), "A long reply may still be on screen while its bottom is far away")
        XCTAssertTrue(NativeTimelineStreamingDeferralPolicy.shouldDeferLiveTailRender(
            messageID: "tail",
            isUserScrollingOrDecelerating: true,
            isFarFromBottom: false,
            visibility: ChatSwiftUIStreamingTailVisibilityState(messageID: "tail", isVisible: false)
        ))
    }
}
