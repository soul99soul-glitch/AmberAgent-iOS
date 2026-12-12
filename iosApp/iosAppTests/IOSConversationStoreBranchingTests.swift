import XCTest
@preconcurrency import Shared
@testable import iosApp

/// Branching parity tests for `IOSConversationStore`.
///
/// These verify the Android `ChatService` branching semantics that iOS now
/// mirrors (selectMessageNode / editMessage / regenerateAtMessage / deleteMessage):
/// the KMP `Conversation` tree carries `List<MessageNode>` where each node holds
/// sibling `UIMessage` variants + a `selectIndex`. The store mutates the tree
/// and persists; `currentMessages` (the flat projection) must reflect the
/// selected variant per node.
@MainActor
final class IOSConversationStoreBranchingTests: XCTestCase {

    private func makeStore() throws -> (IOSConversationStore, URL) {
        let baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSConversationStoreBranchingTests-")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let store = IOSConversationStore(baseDirectory: baseDirectory)
        return (store, baseDirectory)
    }

    /// Seed a conversation with a [user, assistant] turn pair so branching
    /// operations have a node to act on.
    private func seedUserAssistantPair(_ store: IOSConversationStore) async {
        await store.newConversation()
        let messages = [
            UIMessage.companion.user(prompt: "what is 2+2"),
            UIMessage.companion.assistant(prompt: "4")
        ]
        await store.saveCurrent(messages: messages)
    }

    // MARK: - variantInfo

    func testVariantInfoReportsSingleVariantForFreshConversation() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        // Each node starts with exactly one variant.
        let userInfo = store.variantInfo(forMessageIndex: 0)
        XCTAssertEqual(userInfo?.variantCount, 1)
        XCTAssertEqual(userInfo?.selectedIndex, 0)
        XCTAssertFalse(userInfo?.hasMultipleVariants ?? true)
    }

    func testVariantInfoReturnsNilForOutOfRangeIndex() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        XCTAssertNil(store.variantInfo(forMessageIndex: -1))
        XCTAssertNil(store.variantInfo(forMessageIndex: 99))
    }

    // MARK: - appendVariant (edit / regenerate primitive)

    func testAppendVariantAddsSiblingAndSelectsIt() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        // Append a new assistant variant to the assistant node (index 1).
        let newNode = await store.appendVariant(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "It is four.")
        )
        XCTAssertEqual(newNode, 1)

        // The node now has two variants, the second selected.
        let info = store.variantInfo(forMessageIndex: 1)
        XCTAssertEqual(info?.variantCount, 2)
        XCTAssertEqual(info?.selectedIndex, 1)
        XCTAssertTrue(info?.hasMultipleVariants ?? false)

        // The flat projection shows the newly-selected variant.
        XCTAssertEqual(store.currentMessages[1].toText(), "It is four.")
    }

    // MARK: - selectVariant

    func testSelectVariantSwitchesTheVisibleMessage() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        // Add a second assistant variant, then switch back to the first.
        _ = await store.appendVariant(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "It is four.")
        )
        XCTAssertEqual(store.currentMessages[1].toText(), "It is four.")

        await store.selectVariant(messageIndex: 1, variantIndex: 0)
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.selectedIndex, 0)
        XCTAssertEqual(store.currentMessages[1].toText(), "4")
    }

    func testSelectVariantIgnoresInvalidVariantIndex() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        // Out-of-range and same-as-current must be no-ops.
        let before = store.currentMessages[1].toText()
        await store.selectVariant(messageIndex: 1, variantIndex: 99)
        await store.selectVariant(messageIndex: 1, variantIndex: 0)
        XCTAssertEqual(store.currentMessages[1].toText(), before)
    }

    func testTargetedBranchOperationsDoNotReplaceAnotherCurrentConversation() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await store.newConversation()
        await store.saveCurrent(messages: [
            UIMessage.companion.user(prompt: "A first"),
            UIMessage.companion.assistant(prompt: "A original"),
            UIMessage.companion.user(prompt: "A stale follow-up"),
            UIMessage.companion.assistant(prompt: "A stale answer"),
        ])
        let conversationA = try XCTUnwrap(store.currentConversation?.id)
        _ = await store.appendVariant(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "A alternate")
        )

        await store.newConversation()
        await store.saveCurrent(messages: [UIMessage.companion.user(prompt: "B stays visible")])
        let conversationB = try XCTUnwrap(store.currentConversation?.id)

        let didSelect = await store.selectVariant(
            messageIndex: 1,
            variantIndex: 0,
            conversationId: conversationA
        )
        let didDelete = await store.deleteMessage(messageIndex: 3, conversationId: conversationA)
        let didTruncate = await store.truncateAfter(messageIndex: 1, conversationId: conversationA)
        let appendedIndex = await store.appendVariant(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "A edited"),
            conversationId: conversationA
        )
        let didRegenerate = await store.appendVariantAndTruncateAfter(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "A regenerated"),
            conversationId: conversationA
        )

        XCTAssertTrue(didSelect)
        XCTAssertTrue(didDelete)
        XCTAssertTrue(didTruncate)
        XCTAssertEqual(appendedIndex, 1)
        XCTAssertTrue(didRegenerate)

        XCTAssertEqual(store.currentConversation?.id, conversationB)
        XCTAssertEqual(store.currentMessages.map { $0.toText() }, ["B stays visible"])
        let storedMessagesA = await store.messages(for: conversationA)
        let messagesA = try XCTUnwrap(storedMessagesA)
        XCTAssertEqual(messagesA.map { $0.toText() }, ["A first", "A regenerated"])
    }

    // MARK: - truncateAfter (regenerate-from-USER primitive)

    func testTruncateAfterDropsNodesBeyondTheIndex() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        // Truncate at the user node (index 0): the assistant node is dropped.
        await store.truncateAfter(messageIndex: 0)
        XCTAssertEqual(store.currentMessages.count, 1)
        XCTAssertEqual(store.currentMessages[0].toText(), "what is 2+2")
    }

    func testTruncateAfterAtLastIndexIsNoOp() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        let beforeCount = store.currentMessages.count
        await store.truncateAfter(messageIndex: 1)
        XCTAssertEqual(store.currentMessages.count, beforeCount)
    }

    // MARK: - deleteMessage

    func testDeletedQuoteTargetIsRedactedWhenConversationReopens() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        await seedUserAssistantPair(store)
        let id = try XCTUnwrap(store.currentConversation?.id)
        let conversation = id.toHexDashString()
        let target = store.currentMessages[0].id.toHexDashString()
        let reply = store.currentMessages[1].id.toHexDashString()
        store.interactionStore.recordOriginAndReply(originRef: nil,
            replyTo: .init(conversationId: conversation, originLedgerId: "local:\(conversation)", eventId: target, role: "user", preview: "private preview"),
            for: reply, in: conversation)
        store.interactionStore.toggleLocalUserReaction(emoji: "👍", for: target, in: conversation)
        let removed = await store.deleteMessage(messageIndex: 0, conversationId: id)
        XCTAssertTrue(removed)
        let restored = IOSConversationStore(baseDirectory: directory)
        let metadata = restored.interactionStore.metadata(for: reply, in: conversation)
        XCTAssertEqual(metadata.replyTo?.unavailable, true)
        XCTAssertEqual(metadata.replyTo?.preview, "")
        XCTAssertTrue(restored.interactionStore.metadata(for: target, in: conversation).isEmpty)
        let deleted = await store.deleteConversation(id: id)
        XCTAssertTrue(deleted)
        XCTAssertTrue(IOSConversationStore(baseDirectory: directory).interactionStore.metadata(for: reply, in: conversation).isEmpty)
    }

    func testDeleteMessageRemovesTheNode() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        await store.deleteMessage(messageIndex: 1)
        XCTAssertEqual(store.currentMessages.count, 1)
        XCTAssertEqual(store.currentMessages[0].toText(), "what is 2+2")
    }

    func testDeleteMessageRemovesWholeNodeIncludingSiblingVariants() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        _ = await store.appendVariant(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "variant answer")
        )
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.variantCount, 2)

        await store.deleteMessage(messageIndex: 1)

        XCTAssertEqual(store.currentMessages.map { $0.toText() }, ["what is 2+2"])
        XCTAssertNil(store.variantInfo(forMessageIndex: 1))
    }

    // MARK: - persistence round-trip

    func testBranchSurvivesReloadFromDisk() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)

        // Append a variant so the assistant node has 2 siblings, select variant 0.
        _ = await store.appendVariant(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "It is four.")
        )
        await store.selectVariant(messageIndex: 1, variantIndex: 0)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)

        // Reopen the store from the same on-disk directory.
        let reopened = IOSConversationStore(baseDirectory: dir)
        await reopened.selectConversation(id: conversationId)

        // The tree (both variants) must round-trip; the selected variant (0)
        // determines the visible message.
        XCTAssertEqual(reopened.variantInfo(forMessageIndex: 1)?.variantCount, 2)
        XCTAssertEqual(reopened.variantInfo(forMessageIndex: 1)?.selectedIndex, 0)
        XCTAssertEqual(reopened.currentMessages[1].toText(), "4")
    }

    func testAssistantRegenerateAppendsVariantAndDropsStaleNodes() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await store.newConversation()
        let messages = [
            UIMessage.companion.user(prompt: "question"),
            UIMessage.companion.assistant(prompt: "old answer"),
            UIMessage.companion.user(prompt: "stale follow up")
        ]
        await store.saveCurrent(messages: messages)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)

        let saved = await store.appendVariantAndTruncateAfter(
            messageIndex: 1,
            message: UIMessage.companion.assistant(prompt: "new answer"),
            conversationId: conversationId
        )

        XCTAssertTrue(saved)
        XCTAssertEqual(store.currentMessages.count, 2, "nodes after the regenerated assistant reply must be dropped")
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.variantCount, 2)
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.selectedIndex, 1)
        XCTAssertEqual(store.currentMessages[1].toText(), "new answer")

        await store.selectVariant(messageIndex: 1, variantIndex: 0)
        XCTAssertEqual(store.currentMessages[1].toText(), "old answer")

        let reopened = IOSConversationStore(baseDirectory: dir)
        await reopened.selectConversation(id: conversationId)
        XCTAssertEqual(reopened.currentMessages.count, 2)
        XCTAssertEqual(reopened.variantInfo(forMessageIndex: 1)?.variantCount, 2)
    }

    func testRegenerationRejectsChangedSelectionWithoutTruncatingLaterTurns() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)
        let original = try XCTUnwrap(store.currentConversation)
        let pending = PendingAssistantRegeneration(
            conversationId: original.id, targetNodeId: original.messageNodes[1].id,
            selectedMessageId: original.currentMessages[1].id, precedingUserId: original.currentMessages[0].id,
            originalTail: [original.currentMessages[1]]
        )
        _ = await store.appendVariant(messageIndex: 1, message: UIMessage.companion.assistant(prompt: "selected"))
        let expected = store.currentMessages + [UIMessage.companion.user(prompt: "later turn")]
        await store.saveCurrent(messages: expected)
        let saved = await store.appendVariantAndTruncateAfter(
            regeneration: pending, message: UIMessage.companion.assistant(prompt: "stale result"),
            conversationId: original.id
        )
        XCTAssertFalse(saved)
        let reloaded = try await store.storage.loadConversation(id: original.id)
        XCTAssertEqual(reloaded?.currentMessages.map(\.id), expected.map(\.id))
        XCTAssertEqual(reloaded?.messageNodes[1].messages.count, 2)
    }

    func testPendingAssistantRegenerateWithoutAssistantOutputDoesNotPersistPrefix() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            autoGenerateResponses: false
        )
        viewModel.conversationStore = store
        viewModel.reloadFromStore()

        _ = await viewModel.persistPendingAssistantRegenerationForTesting(
            conversationId: conversationId,
            targetMessageIndex: 1,
            generatedMessageIndex: 1,
            snapshot: [store.currentMessages[0]]
        )

        XCTAssertEqual(store.currentMessages.map { $0.toText() }, ["what is 2+2", "4"])
        XCTAssertEqual(viewModel.messages.map { $0.toText() }, ["what is 2+2", "4"])
    }

    func testPendingAssistantRegenerateErrorDoesNotBecomeVariant() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        let errorMessage = UIMessage(
            id: KotlinUuid.companion.random(),
            role: MessageRole.assistant,
            parts: [MessageKt.localGenerationErrorTextPart(text: "regeneration failed")],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(),
            autoGenerateResponses: false
        )
        viewModel.conversationStore = store
        viewModel.reloadFromStore()

        let didPersist = await viewModel.persistPendingAssistantRegenerationForTesting(
            conversationId: conversationId,
            targetMessageIndex: 1,
            generatedMessageIndex: 1,
            snapshot: [store.currentMessages[0], errorMessage]
        )

        XCTAssertTrue(didPersist, store.lastIOError?.message ?? "regeneration terminal write was rejected")
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.variantCount, 1)
        XCTAssertEqual(store.currentMessages.map { $0.toText() }, ["what is 2+2", "4", "regeneration failed"])
        XCTAssertEqual(viewModel.messages.map { $0.toText() }, ["what is 2+2", "4", "regeneration failed"])
    }

    func testPendingAssistantRegenerateTruncationKeepsPartialAsVariantAndNoticeAfterIt() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = store
        viewModel.reloadFromStore()

        let didPersist = await viewModel.persistPendingAssistantRegenerationForTesting(
            conversationId: conversationId,
            targetMessageIndex: 1,
            generatedMessageIndex: 1,
            snapshot: [
                store.currentMessages[0],
                UIMessage.companion.assistant(prompt: "partial regenerated answer"),
                ChatGenerationSupport.outputLimitNotice(),
            ]
        )

        XCTAssertTrue(didPersist)
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.variantCount, 2)
        XCTAssertEqual(
            store.currentMessages.map { $0.toText() },
            [
                "what is 2+2",
                "partial regenerated answer",
                ChatGenerationSupport.outputLimitNotice().toText(),
            ]
        )
    }

    func testPendingAssistantRegenerateTruncationWithoutTextKeepsNoticeOutsideVariants() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = store
        viewModel.reloadFromStore()

        let didPersist = await viewModel.persistPendingAssistantRegenerationForTesting(
            conversationId: conversationId,
            targetMessageIndex: 1,
            generatedMessageIndex: 1,
            snapshot: [
                store.currentMessages[0],
                ChatGenerationSupport.outputLimitNotice(),
            ]
        )

        XCTAssertTrue(didPersist)
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.variantCount, 1)
        XCTAssertEqual(
            store.currentMessages.map { $0.toText() },
            ["what is 2+2", "4", ChatGenerationSupport.outputLimitNotice().toText()]
        )
    }

    func testPendingAssistantRegenerateWithoutAnyAssistantOutputReportsFailure() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = store
        viewModel.reloadFromStore()

        let didPersist = await viewModel.persistPendingAssistantRegenerationForTesting(
            conversationId: conversationId,
            targetMessageIndex: 1,
            generatedMessageIndex: 1,
            snapshot: [store.currentMessages[0]]
        )

        XCTAssertFalse(didPersist)
        XCTAssertEqual(store.variantInfo(forMessageIndex: 1)?.variantCount, 1)
        XCTAssertEqual(store.currentMessages.map { $0.toText() }, ["what is 2+2", "4"])
    }

    func testPendingAssistantRegenerateReportsPersistenceFailure() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        await seedUserAssistantPair(store)
        let conversationId = try XCTUnwrap(store.currentConversation?.id)
        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = store
        viewModel.reloadFromStore()
        store.beforePersistForTesting = { _ in
            store.beforePersistForTesting = nil
            await store.deleteConversation(id: conversationId)
        }

        let didPersist = await viewModel.persistPendingAssistantRegenerationForTesting(
            conversationId: conversationId,
            targetMessageIndex: 1,
            generatedMessageIndex: 1,
            snapshot: [
                store.currentMessages[0],
                UIMessage.companion.assistant(prompt: "new answer that cannot persist"),
            ]
        )

        XCTAssertFalse(didPersist)
    }
}
