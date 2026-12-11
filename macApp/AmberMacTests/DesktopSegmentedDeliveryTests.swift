import Foundation
import XCTest
@testable import AmberMac

final class DesktopSegmentedDeliveryTests: XCTestCase {
    // MARK: - Segmented Commit Policy

    func testIncompleteFirstParagraphStaysUncommittedUntilBoundaryThenFlushesOnComplete() {
        let partial = "正在生成第一段内容，还没有换行也没有结束"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: partial, isStreaming: true),
            ""
        )

        let withBlankLine = partial + "\n\n第二段还在流式输出中"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: withBlankLine, isStreaming: true),
            partial
        )

        // Completion flushes 100% of remaining tail without losing a single character.
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: withBlankLine, isStreaming: false),
            withBlankLine
        )
    }

    func testFencedCodeBlockAndDisplayMathNeverSplitBeforeClosing() {
        let openFence = """
        第一段说明。

        ```swift
        func hello() {

            print("inside blank line")
        """
        let committedWhileOpen = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(
            in: openFence,
            isStreaming: true
        )
        XCTAssertEqual(committedWhileOpen, "第一段说明。")

        let closedFence = openFence + "\n}\n```\n后续未完"
        let committedAfterClose = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(
            in: closedFence,
            isStreaming: true
        )
        XCTAssertTrue(committedAfterClose.hasSuffix("}\n```"))
        XCTAssertFalse(committedAfterClose.contains("后续未完"))

        let openMath = "公式如下：\n\n$$\na + b\n\nc + d\n"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: openMath, isStreaming: true),
            "公式如下："
        )

        let closedMath = openMath + "$$\n收尾未完"
        let committedAfterMath = DesktopSegmentedMarkdownCommitPolicy.committedPrefix(
            in: closedMath,
            isStreaming: true
        )
        XCTAssertTrue(committedAfterMath.hasSuffix("c + d\n$$"))
        XCTAssertFalse(committedAfterMath.contains("收尾未完"))
    }

    func testHeadingListItemsTableAndExplicitSplitBoundaries() {
        let headingAndDraft = "## 结论摘要\n正在写正文"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: headingAndDraft, isStreaming: true),
            "## 结论摘要"
        )

        let listProgress = "- 第一条要点\n- 第二条要点\n- 第三条未完"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: listProgress, isStreaming: true),
            "- 第一条要点\n- 第二条要点"
        )

        let tableOpen = "| 指标 | 数值 |\n| --- | --- |\n| 延迟 | 12ms |\n"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: tableOpen, isStreaming: true),
            ""
        )
        let tableClosed = tableOpen + "\n总结未完"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: tableClosed, isStreaming: true),
            "| 指标 | 数值 |\n| --- | --- |\n| 延迟 | 12ms |"
        )

        let splitProgress = "先告诉你重点。\n<amber-split/>\n顺便补充一句未完"
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: splitProgress, isStreaming: true),
            "先告诉你重点。"
        )
    }

    func testMonotonicityAndEmojiUTF16BoundarySafety() {
        let base = "第一段 🎯🚀 完成\n\n第二段开始"
        let firstCount = DesktopSegmentedMarkdownCommitPolicy.committedUTF16Count(
            in: base,
            isStreaming: true
        )
        XCTAssertGreaterThan(firstCount, 0)

        // Passing a previously committed offset never retreats.
        let keptCount = DesktopSegmentedMarkdownCommitPolicy.committedUTF16Count(
            in: base + "继续",
            isStreaming: true,
            previouslyCommittedUTF16Count: firstCount
        )
        XCTAssertGreaterThanOrEqual(keptCount, firstCount)

        // Mid-surrogate UTF-16 slice aligns cleanly to composed character boundary.
        let emojiText = "A🎯B"
        let sliced = DesktopSegmentedMarkdownCommitPolicy.slicedPrefix(of: emojiText, utf16Count: 2)
        XCTAssertEqual(sliced, "A")
    }

    // MARK: - Settings Default & Persistence

    @MainActor
    func testReplyDeliveryModeDefaultsToSegmentedAndPersistsToggle() {
        let suiteName = "DesktopSegmentedDeliveryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = InMemoryCredentialStore()
        let settings = DesktopSettings(defaults: defaults, credentials: store)
        XCTAssertEqual(settings.replyDeliveryMode, .segmentedBlocks)

        settings.replyDeliveryMode = .streaming
        let reloaded = DesktopSettings(defaults: defaults, credentials: store)
        XCTAssertEqual(reloaded.replyDeliveryMode, .streaming)

        reloaded.replyDeliveryMode = .segmentedBlocks
        let reloadedAgain = DesktopSettings(defaults: defaults, credentials: store)
        XCTAssertEqual(reloadedAgain.replyDeliveryMode, .segmentedBlocks)
    }

    // MARK: - Two-Row Composer Model & Thinking Presentation

    func testCompactModelNameAndThinkingSignalBars() {
        let routerModel = DesktopModelConfiguration(modelID: "mify/easyrouter/gemini-4-neon")
        XCTAssertEqual(DesktopComposerModelPresentation.compactDisplayName(for: routerModel), "gemini-4-neon")

        let customNamed = DesktopModelConfiguration(modelID: "mify/easyrouter/gemini-4-neon", name: "Gemini 4 Neon")
        XCTAssertEqual(DesktopComposerModelPresentation.compactDisplayName(for: customNamed), "Gemini 4 Neon")

        XCTAssertEqual(DesktopComposerModelPresentation.compactDisplayName(for: nil), "选择模型")
        XCTAssertEqual(DesktopComposerModelPresentation.compactThinkingLabel(for: .high), "High")
        XCTAssertEqual(DesktopComposerModelPresentation.thinkingSignalBars(for: .off), 0)
        XCTAssertEqual(DesktopComposerModelPresentation.thinkingSignalBars(for: .low), 1)
        XCTAssertEqual(DesktopComposerModelPresentation.thinkingSignalBars(for: .medium), 2)
        XCTAssertEqual(DesktopComposerModelPresentation.thinkingSignalBars(for: .high), 3)
        XCTAssertEqual(DesktopComposerModelPresentation.thinkingSignalBars(for: .max), 4)
    }

    // MARK: - Thinking Display Mode Persistence & Compatibility

    @MainActor
    func testThinkingDisplayModePersistsHiddenCollapsedExpandedAndMigratesLegacy() {
        let suiteName = "DesktopThinkingDisplayModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = InMemoryCredentialStore()
        let settings = DesktopSettings(defaults: defaults, credentials: store)
        XCTAssertEqual(settings.thinkingDisplayMode, .collapsed)
        XCTAssertTrue(settings.showsThinking)

        settings.thinkingDisplayMode = .hidden
        XCTAssertFalse(settings.showsThinking)
        let reloadedHidden = DesktopSettings(defaults: defaults, credentials: store)
        XCTAssertEqual(reloadedHidden.thinkingDisplayMode, .hidden)
        XCTAssertFalse(reloadedHidden.showsThinking)

        reloadedHidden.thinkingDisplayMode = .expanded
        let reloadedExpanded = DesktopSettings(defaults: defaults, credentials: store)
        XCTAssertEqual(reloadedExpanded.thinkingDisplayMode, .expanded)
        XCTAssertTrue(reloadedExpanded.reasoningExpandedByDefault)
    }

    // MARK: - Tool-Round Upfront Ack Flush & Conversational Progress Prompt

    func testToolRoundUpfrontAckFlushesImmediatelyWithoutDoubleNewline() {
        let ack = "行，我这就去翻翻最新榜单。"
        // Normal trailing streaming text without newline stays buffered in segmented mode.
        XCTAssertFalse(
            DesktopSegmentedMarkdownCommitPolicy.shouldFlushTextBlockImmediately(
                isMessageStreaming: true,
                blockIndex: 0,
                totalBlockCount: 1,
                hasActiveToolCall: false
            )
        )
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: ack, isStreaming: true),
            ""
        )

        // Once a tool block follows or a tool call is actively running, the ack flushes immediately.
        XCTAssertTrue(
            DesktopSegmentedMarkdownCommitPolicy.shouldFlushTextBlockImmediately(
                isMessageStreaming: true,
                blockIndex: 0,
                totalBlockCount: 2,
                hasActiveToolCall: false
            )
        )
        XCTAssertTrue(
            DesktopSegmentedMarkdownCommitPolicy.shouldFlushTextBlockImmediately(
                isMessageStreaming: true,
                blockIndex: 0,
                totalBlockCount: 1,
                hasActiveToolCall: true
            )
        )
        XCTAssertEqual(
            DesktopSegmentedMarkdownCommitPolicy.committedPrefix(in: ack, isStreaming: false),
            ack
        )
    }

    @MainActor
    func testRequestMessagesInjectsConversationalProgressGuidance() throws {
        let suiteName = "DesktopConversationalProgressPromptTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = DesktopSettings(defaults: defaults, credentials: InMemoryCredentialStore())
        let knowledge = DesktopKnowledgeStore(directory: tempDir.appendingPathComponent("knowledge", isDirectory: true))
        let soul = DesktopAgentSoulStore(knowledge: knowledge, directory: tempDir.appendingPathComponent("soul", isDirectory: true))
        let conv = DesktopConversation(title: "Test", messages: [DesktopMessage(role: .user, text: "帮我查一下 TGA 2026")])
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conv]),
            provider: SegmentedPromptStubProvider(),
            initialConversations: [conv],
            knowledge: knowledge,
            agentSoul: soul
        )
        let config = DesktopProviderConfiguration(name: "Test", kind: .openAI, baseURL: "https://api.openai.com/v1", modelID: "gpt-5")
        let req = try workspace.requestMessages(conv.messages, conversationID: conv.id, configuration: config)
        let systemText = req.first(where: { $0.role == .system })?.text ?? ""
        XCTAssertTrue(systemText.contains("<operating-guide>"))
        XCTAssertTrue(systemText.contains("紧接着发出工具调用"))
        let reqV1 = try workspace.requestMessages(conv.messages, conversationID: conv.id, configuration: config, rendererVersion: .v1)
        let systemTextV1 = reqV1.first(where: { $0.role == .system })?.text ?? ""
        XCTAssertTrue(systemTextV1.contains(DESKTOP_CONVERSATIONAL_PROGRESS_PROMPT))
        XCTAssertTrue(systemTextV1.contains("绝不能在首轮静默只发 tool_calls"))
    }

    // MARK: - Contiguous Prose Grouping for Cross-Paragraph Selection

    func testMarkdownRenderGroupsMergeContiguousProseAndKeepComplexBlocksSeparate() {
        let markdown = """
        宝宝，刚出炉的热乎终榜！

        ## 年度最佳游戏

        《GTA6》横扫 **8 座奖杯**，详见 [官网](https://example.com/tga)。

        - 最受期待：《巫师 4》
        - 最佳改编：《生化危机》

        ```swift
        print("hello")
        ```

        尾段补充说明。
        """
        let blocks = DesktopMarkdownParser.parse(markdown)
        let groups = DesktopMarkdownRenderGroup.group(blocks)

        // Paragraph + Heading + Paragraph + List merge into 1 contiguous selectable prose group,
        // followed by 1 standalone code block, followed by 1 trailing selectable prose group.
        XCTAssertEqual(groups.count, 3)
        guard case .selectableProse(let firstProse) = groups[0] else {
            return XCTFail("Expected first group to be selectableProse")
        }
        XCTAssertEqual(firstProse.count, 4)

        guard case .single(.code(_, let lang)) = groups[1] else {
            return XCTFail("Expected second group to be standalone code block")
        }
        XCTAssertEqual(lang, "swift")

        guard case .selectableProse(let tailProse) = groups[2] else {
            return XCTFail("Expected third group to be selectableProse")
        }
        XCTAssertEqual(tailProse.count, 1)

        // Attributed string builder produces one unified cross-paragraph string preserving links.
        let attributed = DesktopMarkdownAttributedBuilder.build(
            blocks: firstProse,
            fontFamily: .system,
            fontSize: 15,
            isDark: false
        )
        XCTAssertTrue(attributed.string.contains("宝宝，刚出炉的热乎终榜！"))
        XCTAssertTrue(attributed.string.contains("年度最佳游戏"))
        XCTAssertTrue(attributed.string.contains("《巫师 4》"))
        var foundLink: URL?
        attributed.enumerateAttribute(.link, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
            if let url = value as? URL { foundLink = url }
        }
        XCTAssertEqual(foundLink?.absoluteString, "https://example.com/tga")

        // Inline math blocks stay separate so MathView still renders them accurately.
        let mathBlocks = DesktopMarkdownParser.parse("普通一段。\n\n公式 $E = mc^2$ 在这里。\n\n普通二段。")
        let mathGroups = DesktopMarkdownRenderGroup.group(mathBlocks)
        XCTAssertEqual(mathGroups.count, 3)
        if case .single(.paragraph) = mathGroups[1] {
            // expected
        } else {
            XCTFail("Expected inline-math paragraph to stay a single block")
        }
    }
}

@MainActor
private final class SegmentedPromptStubProvider: DesktopTextProvider {
    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
        DesktopMessage(id: id, role: .user, text: text)
    }

    func start(
        configuration: DesktopProviderConfiguration,
        apiKey: String,
        messages: [DesktopMessage],
        responseID: UUID
    ) throws -> DesktopGeneration {
        DesktopGeneration()
    }
}

private final class InMemoryCredentialStore: DesktopCredentialStore {
    private var values: [UUID: String] = [:]
    func load(id: UUID) throws -> String { values[id] ?? "" }
    func save(_ value: String, id: UUID) throws { values[id] = value }
    func delete(id: UUID) throws { values.removeValue(forKey: id) }
}
