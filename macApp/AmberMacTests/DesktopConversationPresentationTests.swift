import AppKit
import SwiftUI
import XCTest
@testable import AmberMac

final class DesktopConversationPresentationTests: XCTestCase {
    func testTimelineMetadataTracksCanonicalReplacementAndDecode() throws {
        var message = DesktopMessage.remoteAssistantReply(resultID: "task", sourceLabel: "Mac", text: "Done")
        XCTAssertEqual(message.remoteSourceLabel, "Mac")
        let card = CrossDeviceCard(kind: .result, cardId: "result", sourceDeviceId: "a",
            sourceDeviceName: "Phone", title: "Result", status: .done, createdAt: 1, payload: .init())
        message.applyCrossDeviceCard(card)
        let decoded = try DesktopJSON.decode(DesktopMessage.self, from: DesktopJSON.encode(message))
        XCTAssertEqual(decoded.crossDeviceCard, card)
        XCTAssertEqual(decoded.remoteSourceLabel, "Mac")
        message.canonicalJSON = nil
        XCTAssertNil(message.crossDeviceCard)
        XCTAssertNil(message.remoteSourceLabel)
        XCTAssertEqual(decoded.crossDeviceCard, card)
    }

    @MainActor func testReceiptRefreshClearsRemovedEventsAndSupportsBothRepresentations() throws {
        let workspace = DesktopWorkspace.uiFixture()
        let assistant = DesktopMessage(role: .assistant, text: "Card")
        let event = GenUINativeEventReceipt(eventId: "event", surfaceId: "card", revision: 1,
            sourceMessageId: assistant.id.uuidString, action: "submit", values: [:], derived: [:])
        let raw = try XCTUnwrap(event.toJSONString())
        var user = try DesktopGenUIWave2Runtime.userMessageWithGenUiEvent(id: UUID(), text: "OK", eventJSON: raw)
        user.parts = []
        let conversation = DesktopConversation(messages: [assistant, user])
        let source = GenUINativeSource(conversationID: conversation.id.uuidString, branchNodeID: "main",
            messageID: assistant.id.uuidString, surfaceID: "card", revision: 1)
        workspace.conversations = [conversation]
        workspace.refreshIntelligentUIReceipts(for: conversation.id)
        XCTAssertTrue(workspace.genUINativeHost.isSubmitted(source: source))
        workspace.conversations[0].messages = [assistant]
        workspace.refreshIntelligentUIReceipts(for: conversation.id)
        XCTAssertFalse(workspace.genUINativeHost.isSubmitted(source: source))
        user.canonicalJSON = nil
        user.parts = [.text("OK", genUiEventJSON: raw)]
        workspace.conversations[0].messages.append(user)
        workspace.refreshIntelligentUIReceipts(for: conversation.id)
        XCTAssertTrue(workspace.genUINativeHost.isSubmitted(source: source))
    }

    func testSummaryRemovesMarkdownSyntaxButPreservesCodeAndTableContent() {
        let text = """
        ## **结果**
        - [x] 阅读 [文档](https://example.com)
        > `snake_case` 与 *重点*
        | 方式 | 状态 |
        | --- | :---: |
        | 流式 | 完成 |
        ```swift
        let value = "a|b"
        ```
        """
        XCTAssertEqual(DesktopConversationPresentation.cleanSummary(text, limit: 200),
            "结果 阅读 文档 snake_case 与 重点 方式 状态 流式 完成 let value = \"a|b\"")
    }

    func testSummaryHandlesUnfinishedFenceWhitespaceAndCharacterLimit() {
        XCTAssertEqual(DesktopConversationPresentation.cleanSummary("~~~swift\n  let value = 1\n\nprint(value)"), "let value = 1 print(value)")
        XCTAssertEqual(DesktopConversationPresentation.cleanSummary(" \n\t "), "")
        XCTAssertEqual(DesktopConversationPresentation.cleanSummary("👨‍👩‍👧‍👦中文摘要", limit: 4), "👨‍👩‍👧‍👦中文…")
        XCTAssertEqual(DesktopConversationPresentation.cleanSummary("内容", limit: 0), "")
        XCTAssertEqual(DesktopConversationPresentation.cleanSummary("A | B 与 C:\\temp"), "A | B 与 C:\\temp")
    }

    func testWhitespaceQueryReturnsPinnedThenRecentWithStableTieBreak() {
        let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let first = DesktopConversation(id: firstID, title: "较早", updatedAt: Date(timeIntervalSince1970: 1))
        let second = DesktopConversation(id: secondID, title: "较新", updatedAt: Date(timeIntervalSince1970: 2))
        let pinned = DesktopConversation(title: "置顶", updatedAt: Date(timeIntervalSince1970: 0), isPinned: true)
        let results = DesktopConversationPresentation.search([first, second, pinned], query: " \n\t")
        XCTAssertEqual(results.map(\.conversationID), [pinned.id, second.id, first.id])
        XCTAssertTrue(results.allSatisfy { $0.kind == .recent && $0.messageID == nil && $0.matchRange == nil })
        let sameDate = DesktopConversation(id: secondID, title: "同时间", updatedAt: first.updatedAt)
        XCTAssertEqual(DesktopConversationPresentation.search([sameDate, first], query: "").map(\.conversationID), [firstID, secondID])
    }

    func testTitleMatchesSortBeforeMessageMatchesAndLatestMatchingMessageWins() throws {
        let older = DesktopMessage(role: .user, text: "最初的 Swift 内容")
        let latest = DesktopMessage(role: .assistant, text: "最新的 **SWIFT** 内容")
        let byMessage = DesktopConversation(title: "编程", updatedAt: Date(timeIntervalSince1970: 20), messages: [older, latest], isPinned: true)
        let byTitle = DesktopConversation(title: "swift 计划", updatedAt: Date(timeIntervalSince1970: 1))
        let results = DesktopConversationPresentation.search([byMessage, byTitle], query: "sWiFt")
        XCTAssertEqual(results.map(\.kind), [.title, .message])
        XCTAssertEqual(results.last?.messageID, latest.id)
        let result = try XCTUnwrap(results.last)
        XCTAssertEqual(String(result.snippet[try XCTUnwrap(result.matchRange)]), "SWIFT")
        XCTAssertEqual(result.messageCount, 2)
    }

    func testChineseEmojiAndNormalizedWhitespaceHighlightsUseSnippetStringIndices() throws {
        let message = DesktopMessage(role: .assistant, text: String(repeating: "前文👨‍👩‍👧‍👦", count: 20) + " 中文\n\t重点 " + String(repeating: "后文", count: 30))
        let conversation = DesktopConversation(title: "测试", messages: [message])
        let result = try XCTUnwrap(DesktopConversationPresentation.search([conversation], query: " 中文   重点 ", snippetLimit: 32).first)
        XCTAssertLessThanOrEqual(result.snippet.count, 32)
        XCTAssertEqual(String(result.snippet[try XCTUnwrap(result.matchRange)]), "中文 重点")
        XCTAssertTrue(result.snippet.hasPrefix("…"))
        XCTAssertTrue(result.snippet.hasSuffix("…"))
    }

    func testLongQueryProducesBoundedHighlightedSnippetAndSystemTextIsNotSearchable() throws {
        let query = String(repeating: "中文", count: 20)
        let conversation = DesktopConversation(title: "测试", messages: [
            DesktopMessage(role: .system, text: "系统秘密"),
            DesktopMessage(role: .user, text: "前文" + query + "后文")
        ])
        let result = try XCTUnwrap(DesktopConversationPresentation.search([conversation], query: query, snippetLimit: 12).first)
        XCTAssertLessThanOrEqual(result.snippet.count, 12)
        XCTAssertFalse(result.snippet[try XCTUnwrap(result.matchRange)].isEmpty)
        XCTAssertTrue(DesktopConversationPresentation.search([conversation], query: "系统秘密").isEmpty)
        XCTAssertEqual(result.messageCount, 2)
    }

    func testRecentSummarySkipsEmptyAndSystemMessages() {
        let conversation = DesktopConversation(messages: [
            DesktopMessage(role: .user, text: "## 保留 **内容**"),
            DesktopMessage(role: .assistant, text: " \n "),
            DesktopMessage(role: .system, text: "不展示的系统消息")
        ])
        XCTAssertEqual(DesktopConversationPresentation.summary(for: conversation), "保留 内容")
        XCTAssertEqual(DesktopConversationPresentation.summary(for: DesktopConversation()), "还没有消息")
    }

    func testTranscriptTimestampParsingAndCenteredSeparatorFormatting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let msg = DesktopMessage(
            role: .user,
            text: "早安",
            canonicalJSON: #"{"id":"00000000-0000-0000-0000-000000000001","role":"user","createdAt":"2026-12-09T08:46:12.345","parts":[{"type":"text","text":"早安"}]}"#
        )
        let morning = try XCTUnwrap(msg.effectiveCreatedAt)
        let afternoon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 14, minute: 4)))
        let twoMinutesLater = morning.addingTimeInterval(120)
        let yesterdayEvening = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 21, minute: 30)))

        XCTAssertTrue(DesktopTranscriptTimestampFormatter.shouldShowSeparator(previous: nil, current: morning, calendar: calendar))
        XCTAssertFalse(DesktopTranscriptTimestampFormatter.shouldShowSeparator(previous: morning, current: twoMinutesLater, calendar: calendar))
        XCTAssertTrue(DesktopTranscriptTimestampFormatter.shouldShowSeparator(previous: morning, current: afternoon, calendar: calendar))
        XCTAssertEqual(DesktopTranscriptTimestampFormatter.label(for: morning, now: afternoon, calendar: calendar), "8:46")
        XCTAssertEqual(DesktopTranscriptTimestampFormatter.label(for: afternoon, now: afternoon, calendar: calendar), "14:04")
        XCTAssertEqual(DesktopTranscriptTimestampFormatter.label(for: yesterdayEvening, now: afternoon, calendar: calendar), "昨天 21:30")
    }
}
