import AVFoundation
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSVoiceCallEnhancementsTests: XCTestCase {

    override func tearDown() {
        VoiceCallRuntimeRegistry.shared.resetForTesting()
        super.tearDown()
    }

    // MARK: - 1. Verbal Approval & ask_user Decision Matching

    func testVerbalApprovalLowRiskAllowsHighConfidenceAndBlocksNegationOrAmbiguity() {
        let lowRisk = VoicePendingInteraction.approval(.init(
            id: "req-1",
            category: .search,
            title: "执行网络搜索",
            summary: "明天上海天气",
            isHighRisk: false,
            allowsVerbalApprove: true,
            requestRunId: nil
        ))

        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(utterance: "好的，批准吧", interaction: lowRisk),
            .approve
        )
        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(utterance: "拒绝，先别搜了", interaction: lowRisk),
            .deny
        )
        if case .approve = VoiceInteractiveDecisionMatcher.match(utterance: "不太好吧", interaction: lowRisk) {
            XCTFail("Embedded negation must never be misclassified as approve")
        }
        if case .ambiguous = VoiceInteractiveDecisionMatcher.match(utterance: "嗯我想想再看看", interaction: lowRisk) {
            // expected
        } else {
            XCTFail("Hesitation must return ambiguous")
        }
    }

    func testHighRiskApprovalRequiresStrongOrSecondConfirmationAndForegroundOnlyNeverApproves() {
        let destructive = VoicePendingInteraction.approval(.init(
            id: "req-del",
            category: .mcp,
            title: "确认日历操作",
            summary: "删除日历事件",
            isHighRisk: true,
            allowsVerbalApprove: true,
            requestRunId: nil
        ))

        // First casual "好的" must NEVER approve destructive high-risk action.
        if case .needsHighRiskSecondConfirmation = VoiceInteractiveDecisionMatcher.match(
            utterance: "好的",
            interaction: destructive,
            awaitingHighRiskConfirmation: false
        ) {
            // expected
        } else {
            XCTFail("Casual approval must trigger second confirmation for high-risk actions")
        }

        // Explicit strong confirmation phrase approves.
        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(
                utterance: "我确认执行",
                interaction: destructive,
                awaitingHighRiskConfirmation: false
            ),
            .approve
        )
        for text in ["我还没确认删除", "确认执行还是先看看", "我确认执行吗"] {
            guard case .ambiguous = VoiceInteractiveDecisionMatcher.match(utterance: text, interaction: destructive) else {
                return XCTFail("Unexpected match for \(text)")
            }
        }

        // Second-turn explicit confirmation approves.
        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(
                utterance: "确认",
                interaction: destructive,
                awaitingHighRiskConfirmation: true
            ),
            .approve
        )

        // Denying is always allowed immediately.
        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(utterance: "不要删", interaction: destructive),
            .deny
        )

        // Foreground-only gate can never be verbally approved, even with strong phrase.
        let screenOnly = VoicePendingInteraction.approval(.init(
            id: "req-ssh",
            category: .ish,
            title: "执行 Remote SSH",
            summary: "ssh prod",
            isHighRisk: true,
            allowsVerbalApprove: false,
            requestRunId: "run-1"
        ))
        if case .requiresScreenApproval = VoiceInteractiveDecisionMatcher.match(
            utterance: "确认执行",
            interaction: screenOnly,
            awaitingHighRiskConfirmation: true
        ) {
            // expected
        } else {
            XCTFail("Foreground-only approval must never be granted verbally")
        }
    }

    func testAskUserMatcherParsesOrdinalLetterTextAndFreeformAnswers() {
        let ask = VoicePendingInteraction.askUser(.init(
            id: "ask-1",
            question: "你想把会议改到哪个时间段？",
            options: ["明天上午十点", "明天下午三点", "周五上午九点"]
        ))

        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(utterance: "选第二个吧", interaction: ask),
            .selectOption(index: 1, value: "明天下午三点")
        )
        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(utterance: "选C", interaction: ask),
            .selectOption(index: 2, value: "周五上午九点")
        )
        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(utterance: "就明天上午十点", interaction: ask),
            .selectOption(index: 0, value: "明天上午十点")
        )
        XCTAssertEqual(
            VoiceInteractiveDecisionMatcher.match(utterance: "都改到下周一早上", interaction: ask),
            .freeformAnswer("都改到下周一早上")
        )
        if case .ambiguous = VoiceInteractiveDecisionMatcher.match(utterance: "嗯", interaction: ask) {
            // expected
        } else {
            XCTFail("Tiny filler must not be treated as a valid ask_user answer")
        }
        guard case .ambiguous = VoiceInteractiveDecisionMatcher.match(utterance: "第一项或者第二项", interaction: ask) else {
            return XCTFail("A choice with two ordinal references is ambiguous")
        }
    }

    // MARK: - 2. Dual-Track Delivery Formatter

    func testVoiceOutputKeepsOnlyAnswerAcrossReasoningAndStatusLines() {
        let reply = "正在思考…\n<think>内部推理\n第二行</think>可以出发了。<think>还没结束"
        XCTAssertEqual(VoiceDualTrackFormatter.format(reply).spokenSummary, "可以出发了。")
        XCTAssertEqual(VoiceDualTrackFormatter.formatForRealtimeDelegation(reply, producedVisibleTimelineReply: false), "可以出发了。")
        XCTAssertEqual(VoiceCallWork.summary(host: "Mac", text: reply), "Mac有结果了。可以出发了。")
        XCTAssertEqual(VoiceDualTrackFormatter.stripFormatting("先说结论。<THINK>内部推理"), "先说结论。")
        XCTAssertEqual(VoiceDualTrackFormatter.stripFormatting("我正在思考这个问题。"), "我正在思考这个问题。")
        XCTAssertTrue(VoiceMilestoneThrottle.isInternal("<think>内部推理"))
        XCTAssertEqual(SpeechTextNormalizer.normalizeForSpeech("正在思考中…\n<think>不要念出来</think>可以出发了。"), "可以出发了。")
        XCTAssertEqual(SpeechTextNormalizer.assistantReply("正在思考中", streaming: true), "")
        XCTAssertEqual(SpeechTextNormalizer.assistantReply("先看这里。<think mode=\"deep\"", streaming: true), "先看这里。")
    }

    func testDualTrackFormatterStripsMarkdownCodeAndURLsAndAddsScreenHint() {
        let rich = """
        ### 修复已完成

        我已经定位到根因并修改了缓存逻辑，现在切回对话页不再卡顿。

        ```swift
        func cachedLayout() -> CGFloat { return 48 }
        ```

        详情参考 [发布说明](https://example.com/release/123) 和 https://example.com/docs/perf
        - 第一项检查通过
        - 第二项内存下降 30%
        - 第三项冷启动无回归
        """

        let result = VoiceDualTrackFormatter.format(rich, producedVisibleTimelineReply: true)
        XCTAssertTrue(result.hasRichScreenContent)
        XCTAssertFalse(result.spokenSummary.contains("```"))
        XCTAssertFalse(result.spokenSummary.contains("https://"))
        XCTAssertFalse(result.spokenSummary.contains("###"))
        XCTAssertTrue(result.spokenSummary.contains("对话里"))
        XCTAssertLessThanOrEqual(result.spokenSummary.count, 160)

        let shortPlain = VoiceDualTrackFormatter.format("明天上海多云，18到24度。", producedVisibleTimelineReply: true)
        XCTAssertFalse(shortPlain.hasRichScreenContent)
        XCTAssertEqual(shortPlain.spokenSummary, "明天上海多云，18到24度。")

        let longPlain = "你刚才说的那个安排挺合理的。我顺着你的节奏再补几句细节，" + String(repeating: "明天出门前记得带件薄外套，路上风会稍微有点凉。", count: 8) + "回头到了地方再跟我说一声。"
        XCTAssertGreaterThan(longPlain.count, VoiceDualTrackFormatter.defaultMaxSpokenChars)
        for visible in [false, true] {
            let formatted = VoiceDualTrackFormatter.format(longPlain, producedVisibleTimelineReply: visible)
            XCTAssertFalse(formatted.hasRichScreenContent)
            XCTAssertTrue(formatted.spokenSummary.contains("回头到了地方再跟我说一声"))
            XCTAssertFalse(formatted.spokenSummary.contains("对话里"))
        }

        let casual = VoiceDualTrackFormatter.format("好呀~~~" + longPlain)
        XCTAssertFalse(casual.hasRichScreenContent)
        XCTAssertTrue(casual.spokenSummary.hasSuffix("回头到了地方再跟我说一声。"))

        let background = VoiceCallWork.summary(host: "Mac", text: longPlain)
        XCTAssertFalse(background.contains("回头到了地方再跟我说一声"))
        XCTAssertTrue(background.contains("对话里"))
        XCTAssertFalse(VoiceDualTrackFormatter.format(longPlain, speakFullProse: false).hasRichScreenContent)
        for markdown in ["继续说。\n  ## 结论", "+ 甲\n+ 乙\n+ 丙"] {
            XCTAssertTrue(VoiceDualTrackFormatter.format(markdown).hasRichScreenContent)
        }

        let table = VoiceDualTrackFormatter.format("车型 | 价格\n--- | ---:\n甲 | 280\n首选甲。")
        XCTAssertTrue(table.hasRichScreenContent)
        XCTAssertEqual(table.spokenSummary, "首选甲。完整内容我发在对话里了。")

        let longList = "给你挑了三个方案：\n- 方案一离地铁近\n- 方案二更安静\n- 方案三性价比高"
        let listResult = VoiceDualTrackFormatter.format(longList, producedVisibleTimelineReply: true)
        XCTAssertTrue(listResult.hasRichScreenContent)
        XCTAssertTrue(listResult.spokenSummary.contains("完整内容我发在对话里了"))
    }

    // MARK: - 3. Active Delegation 3-State Router & Milestone Throttle

    func testActiveDelegationRouterDistinguishesCancelSteerAndSideChat() {
        XCTAssertEqual(
            VoiceActiveDelegationRouter.route(utterance: "算了别查了，取消任务"),
            .cancel
        )
        XCTAssertEqual(
            VoiceActiveDelegationRouter.route(utterance: "对了，只看上午十点以前的复兴号"),
            .steer(instruction: "对了，只看上午十点以前的复兴号")
        )
        XCTAssertEqual(
            VoiceActiveDelegationRouter.route(utterance: "高铁票优先选二等座"),
            .steer(instruction: "高铁票优先选二等座")
        )
        XCTAssertEqual(
            VoiceActiveDelegationRouter.route(utterance: "哈哈你今天声音听起来挺精神的"),
            .sideChat
        )
        XCTAssertEqual(
            VoiceActiveDelegationRouter.route(utterance: "嗯"),
            .sideChat
        )
        XCTAssertEqual(VoiceActiveDelegationRouter.route(utterance: "对了，高铁票查到哪了"), .sideChat)
    }

    func testMilestoneThrottleFiltersNoiseDeduplicatesAndRespectsSixSecondInterval() {
        var throttle = VoiceMilestoneThrottle(minIntervalSeconds: 6.0)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Generic noise is filtered.
        XCTAssertNil(throttle.accept(status: "正在思考…", now: t0))
        XCTAssertNil(throttle.accept(status: "正在由 Amber 主脑处理任务…", now: t0))

        for status in ["正在思考 · 计划", "思考中…检索", "正在调用 search_web…", "正在调用：get_time", "search_web", "  正在思考...  "] {
            XCTAssertNil(throttle.accept(status: status, now: t0), status)
        }

        // Meaningful milestone passes.
        XCTAssertEqual(throttle.accept(status: "已经找到相关资料。", now: t0), "已经找到相关资料。")

        // Within 6s window is throttled even if status text changes.
        XCTAssertNil(throttle.accept(status: "正在读取网页内容…", now: t0.addingTimeInterval(3.0)))

        // Same status after >= 6s is deduplicated.
        XCTAssertNil(throttle.accept(status: "已经找到相关资料。", now: t0.addingTimeInterval(7.0)))

        // Distinct milestone after >= 6s passes.
        XCTAssertEqual(
            throttle.accept(status: "正在整理对比结果…", now: t0.addingTimeInterval(7.0)),
            "正在整理对比结果…"
        )
        XCTAssertNil(throttle.accept(status: "已经找到相关资料。", now: t0.addingTimeInterval(14)))
    }

    func testVoiceClockAndCompanionSilenceWindows() throws {
        let start = Date(timeIntervalSince1970: 0)
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var clock = VoiceCallPacing(start: start)
        let now = start.addingTimeInterval(195)
        XCTAssertTrue(clock.anchor(now: now, zone: zone).contains("1970年1月1日 星期四 08:03:15"))
        XCTAssertTrue(clock.anchor(now: now, zone: zone).contains("Asia/Shanghai"))
        XCTAssertTrue(clock.anchor(now: now, zone: zone).contains("08:00:00"))
        XCTAssertEqual(clock.tag(now: now, zone: zone), "[当前 08:03 · 已通话 3 分钟 · 距上次互动 3 分钟]")
        XCTAssertTrue(clock.configure(.init(enabled: true), now: start))
        XCTAssertEqual(clock.companionEnd, start.addingTimeInterval(1800))
        func tick(_ seconds: TimeInterval, busy: Bool = false) -> VoiceCallPacing.Pulse? {
            clock.pulse(now: start.addingTimeInterval(seconds), busy: busy, hasWork: false)
        }
        XCTAssertNil(tick(9))
        XCTAssertNil(tick(10, busy: true))
        XCTAssertEqual(tick(11), .companion(minutesLeft: 30))
        XCTAssertNil(tick(20))
        XCTAssertEqual(tick(21), .companion(minutesLeft: 30))
        XCTAssertEqual(tick(560), .companion(minutesLeft: 21))
        XCTAssertEqual(tick(1680), .offerExtension)
        XCTAssertEqual(tick(1700), .companion(minutesLeft: 2))
        XCTAssertTrue(clock.configure(.init(enabled: true, durationMinutes: 15), now: start.addingTimeInterval(1710)))
        XCTAssertEqual(clock.companionEnd, start.addingTimeInterval(2700))
        XCTAssertEqual(tick(1800), .companion(minutesLeft: 15))
        XCTAssertEqual(tick(2580), .offerExtension)
        XCTAssertNil(tick(2700, busy: true))
        XCTAssertEqual(tick(2701), .goodbye)
    }

    func testDynamicPacingWindowsAndExtensionRemainIndependent() throws {
        let start = Date(timeIntervalSince1970: 0)
        var clock = VoiceCallPacing(start: start)
        func tick(_ seconds: Double, supported: Bool = true) -> VoiceCallPacing.Pulse? {
            clock.pulse(now: start.addingTimeInterval(seconds), busy: false, hasWork: false, supportsTimedPrompt: supported)
        }
        for interval in [10, 30, 120] {
            clock = VoiceCallPacing(start: start)
            XCTAssertTrue(clock.configure(.init(enabled: true, intervalSeconds: interval == 10 ? nil : interval), now: start))
            XCTAssertNil(tick(Double(interval - 1)))
            XCTAssertEqual(tick(Double(interval)), .companion(minutesLeft: 30 - interval / 60))
        }
        let end = try XCTUnwrap(clock.companionEnd)
        XCTAssertTrue(clock.configure(.init(enabled: true, intervalSeconds: 60), now: start.addingTimeInterval(1670)))
        XCTAssertNil(tick(1679))
        XCTAssertNil(tick(1680, supported: false))
        XCTAssertEqual(tick(1680), .offerExtension)
        XCTAssertTrue(clock.configure(.init(enabled: true, intervalSeconds: 30), now: start.addingTimeInterval(1740)))
        XCTAssertEqual(clock.companionEnd, end)
        XCTAssertNil(tick(1750))
        XCTAssertEqual(tick(1770), .companion(minutesLeft: 1))
        XCTAssertTrue(clock.configure(.init(enabled: true, durationMinutes: 3, intervalSeconds: 180), now: start.addingTimeInterval(1770)))
        XCTAssertEqual(clock.companionEnd, end.addingTimeInterval(180))
        XCTAssertNil(tick(1860))
        XCTAssertEqual(tick(1950), .offerExtension)
        XCTAssertTrue(clock.configure(.init(enabled: true), now: start.addingTimeInterval(1951)))
        XCTAssertEqual(clock.companionEnd, end.addingTimeInterval(1980))
        XCTAssertEqual(clock.intervalSeconds, 180)
    }

    func testOneShotDefersRegularPulsesFromToolAndClassicReply() throws {
        let start = Date(timeIntervalSince1970: 0)
        let tool = try XCTUnwrap(VoiceCompanionRequest.decode(#"{"enabled":true,"intervalSeconds":10,"nextInSeconds":120}"#))
        let reply = try XCTUnwrap(VoicePulseReply.parse(#"{"say":null,"nextInSeconds":120}"#))
        XCTAssertNil(reply.speech)
        for request in [tool, try XCTUnwrap(reply.pacing)] {
            var clock = VoiceCallPacing(start: start)
            XCTAssertTrue(clock.configure(.init(enabled: true, intervalSeconds: 10), now: start))
            XCTAssertTrue(clock.configure(request, now: start))
            func tick(_ seconds: Double) -> VoiceCallPacing.Pulse? {
                clock.pulse(now: start.addingTimeInterval(seconds), busy: false, hasWork: false)
            }
            XCTAssertNil(tick(10))
            XCTAssertNil(tick(119))
            XCTAssertEqual(tick(120), .companion(minutesLeft: 28))
            XCTAssertNil(clock.nextDueAt)
            XCTAssertNil(tick(129))
            XCTAssertEqual(tick(130), .companion(minutesLeft: 28))
        }
    }

    func testSilentShortPulsesDoNotPostponeExtensionOrOverrideQuietMode() throws {
        let start = Date(timeIntervalSince1970: 0)
        var clock = VoiceCallPacing(start: start)
        func tick(_ seconds: Double) -> VoiceCallPacing.Pulse? {
            clock.pulse(now: start.addingTimeInterval(seconds), busy: false, hasWork: false)
        }
        XCTAssertTrue(clock.configure(.init(enabled: true, durationMinutes: 3, intervalSeconds: 5), now: start))
        for second in stride(from: 45, through: 55, by: 5) {
            XCTAssertEqual(tick(Double(second)), .companion(minutesLeft: 3))
            XCTAssertNil(try XCTUnwrap(VoicePulseReply.parse("SILENT")).speech)
        }
        XCTAssertEqual(tick(60), .offerExtension)
        XCTAssertEqual(tick(65), .companion(minutesLeft: 2))
        XCTAssertEqual(tick(70), .companion(minutesLeft: 2))
        for interval in [0, 5] {
            clock = VoiceCallPacing(start: start)
            XCTAssertTrue(clock.configure(.init(enabled: true, durationMinutes: 2, intervalSeconds: interval, nextInSeconds: 90), now: start))
            clock.noteBusy(at: start.addingTimeInterval(5))
            XCTAssertNil(tick(14))
            XCTAssertEqual(tick(15), interval == 0 ? nil : .offerExtension)
            XCTAssertEqual(tick(90), .companion(minutesLeft: 1))
            XCTAssertEqual(tick(120), .goodbye)
        }
    }

    func testQuietModeOneShotAndDuplexDoNotConsumeUnsendableEvents() throws {
        let start = Date(timeIntervalSince1970: 0)
        var clock = VoiceCallPacing(start: start)
        func tick(_ seconds: Double, supported: Bool = true) -> VoiceCallPacing.Pulse? {
            clock.pulse(now: start.addingTimeInterval(seconds), busy: false, hasWork: false, supportsTimedPrompt: supported)
        }
        XCTAssertNil(tick(150, supported: false))
        XCTAssertEqual(tick(151), .checkIn)
        XCTAssertEqual(tick(540, supported: false), .goodbye)
        XCTAssertTrue(clock.configure(.init(enabled: true, durationMinutes: 1, intervalSeconds: 0, nextInSeconds: 90), now: start))
        let status = clock.statusFields(at: start, supportsTimedPrompt: false)
        XCTAssertEqual(status["exceedsCompanionEnd"] as? Bool, true)
        XCTAssertEqual(status["nextDueAtMs"] as? Int64, 90_000)
        XCTAssertEqual(status["quietMode"] as? Bool, true)
        XCTAssertNotNil(status["timedPromptNote"])
        XCTAssertNil(tick(59))
        XCTAssertEqual(tick(60, supported: false), .goodbye)
        XCTAssertTrue(clock.configure(.init(enabled: true, durationMinutes: 1), now: start.addingTimeInterval(59)))
        XCTAssertNil(tick(89))
        XCTAssertNil(tick(90, supported: false))
        clock.noteBusy(at: start.addingTimeInterval(91))
        XCTAssertEqual(tick(92), .companion(minutesLeft: 1))
        XCTAssertNil(clock.nextDueAt)
        XCTAssertNil(tick(119))
        XCTAssertEqual(tick(120), .goodbye)
        XCTAssertTrue(clock.configure(.init(enabled: true, nextInSeconds: 5), now: start))
        XCTAssertTrue(clock.configure(.init(enabled: true, intervalSeconds: 10), now: start))
        XCTAssertNil(clock.nextDueAt)
        clock.noteBusy(at: start.addingTimeInterval(5))
        XCTAssertNil(tick(14))
        XCTAssertEqual(tick(15), .offerExtension)
        XCTAssertTrue(clock.configure(.init(enabled: false), now: start))
        XCTAssertEqual(clock.intervalSeconds, 10)
        XCTAssertNil(clock.companionEnd)
    }

    func testPulseJSONIsValidatedBeforeSpeechAndPacing() throws {
        let nullable = try XCTUnwrap(VoicePulseReply.parse(#"{"say":"喝口水","intervalSeconds":60,"nextInSeconds":null}"#))
        XCTAssertEqual(nullable.speech, "喝口水")
        XCTAssertEqual(nullable.pacing, .init(enabled: true, intervalSeconds: 60))
        let unchanged = try XCTUnwrap(VoicePulseReply.parse(#"{"say":null,"intervalSeconds":null,"nextInSeconds":null}"#))
        XCTAssertNil(unchanged.pacing)
        let parsed = try XCTUnwrap(VoicePulseReply.parse("<think>想想</think>```json\n{\"say\":\"喝口水吧\",\"intervalSeconds\":60}\n```"))
        XCTAssertEqual(parsed.speech, "喝口水吧")
        XCTAssertEqual(parsed.pacing?.intervalSeconds, 60)
        for value in ["null", "\"\"", "\" SILENT \""] {
            let quiet = try XCTUnwrap(VoicePulseReply.parse("{\"say\":\(value),\"next_in_seconds\":120}"))
            XCTAssertNil(quiet.speech)
            XCTAssertEqual(quiet.pacing?.nextInSeconds, 120)
        }
        for value in [#"{"say":"错播""#, #"{"say":true}"#, #"{"say":"错播","intervalSeconds":2}"#,
                      #"{"say":"错播","durationMinutes":3}"#, #"{"say":"错播","nextInSeconds":0}"#,
                      #"{"say":"错播","intervalSeconds":true}"#, #"{"say":"错播","intervalSeconds":5.5}"#,
                      #"{"say":"错播","intervalSeconds":"60"}"#, #"{"say":null,"nextInSeconds":-5}"#] {
            XCTAssertNil(VoicePulseReply.parse(value), value)
        }
        let command = VoiceCompanionRequest.parseDelegationCommand("set_voice_companion_mode(enabled=true, interval_seconds=30, nextInSeconds=120)")
        XCTAssertEqual(command, .set(.init(enabled: true, intervalSeconds: 30, nextInSeconds: 120)))
        XCTAssertEqual(VoiceCompanionRequest.parseDelegationCommand("set_voice_companion_mode(enabled=true, intervalSeconds=5.2)"), .invalidSet)
        XCTAssertEqual(VoiceCompanionRequest.parseDelegationCommand(#"set_voice_companion_mode{"enabled":true,"nextInSeconds":0}"#), .invalidSet)
    }

    func testClassicPulseQuietRescheduleAndStaleReplyNeverReachTranscript() async throws {
        let settings = makeVoiceAuxSettings()
        let profile = TtsEngineProfile(id: "pulse-tts", name: "Pulse", provider: .openaiCompatible,
            baseUrl: "https://example.invalid", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "test", voiceId: "test", speed: 1, instructions: "", streaming: true)
        settings.upsertTtsProfile(profile, apiKey: "fixture", activate: true)
        let recorder = RecordingCompanionTTS()
        let player = IOSTTSPlayer(cloudSynthesizer: recorder, playbackBackend: ImmediateCompanionAudioBackend())
        let aux = ScriptedCompanionAuxProvider(responses: [
            #"{"say":"喝口水吧。","intervalSeconds":30}"#,
            #"{"say":null,"intervalSeconds":0,"nextInSeconds":30}"#,
            #"{"say":"过时的口播","intervalSeconds":5}"#
        ])
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings,
                               autoGenerateResponses: false, auxiliaryTextProvider: aux)
        let pipeline = StubVoiceAudioPipeline()
        let session = VoiceCallSession(permissionChecker: GrantedPermissionChecker(), audioPipeline: pipeline,
            cuePlayer: NoopCuePlayer(), ttsPlayer: player,
            transportFactory: { MockCascadedVoiceTransport(replyText: "") }, postCallDigestEnabled: false)
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        let id = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: id))
        func set(_ input: String) async -> String {
            await VoiceCallSession.executeSetCompanionTool(input, conversationID: id, expectedEpoch: epoch, session: session)
        }
        XCTAssertEqual(pipeline.nearFieldMode, .off)
        let first = await set(#"{"enabled":true,"contextHint":"同一场景"}"#)
        XCTAssertTrue(first.contains(#""intervalSeconds":10"#))
        XCTAssertEqual(pipeline.nearFieldMode, .nearFieldGate)
        settings.voiceSettings.companionNearFieldMode = .voiceLock
        XCTAssertEqual(pipeline.nearFieldMode, .voiceLock)
        NotificationCenter.default.post(name: VoiceLockDenoiser.unavailable, object: nil)
        XCTAssertEqual(settings.voiceSettings.companionNearFieldMode, .nearFieldGate)
        XCTAssertEqual(pipeline.nearFieldMode, .nearFieldGate)
        settings.voiceSettings.companionNearFieldMode = .agcOff
        XCTAssertEqual(pipeline.nearFieldMode, .agcOff)
        session.toggleMute()
        XCTAssertTrue(pipeline.isMuted)
        let end = session.companionEndDate
        let status = { VoiceCallSession.executeGetCompanionStatusTool(conversationID: id, expectedEpoch: epoch, session: session) }
        session.pollProactiveVoice(now: Date().addingTimeInterval(11))
        try await waitUntil { !recorder.spokenTexts.isEmpty && session.phase == .listening }
        XCTAssertTrue(status().contains(#""intervalSeconds":30"#))
        XCTAssertTrue(vm.messages.contains { $0.toText().contains("喝口水吧") })
        session.pollProactiveVoice(now: Date().addingTimeInterval(31))
        try await waitUntil { status().contains(#""quietMode":true"#) }
        XCTAssertEqual(aux.prompts.count, 2)
        XCTAssertTrue(aux.prompts.first?.contains("remainingMinutes=") == true)
        session.pollProactiveVoice(now: Date().addingTimeInterval(29))
        XCTAssertEqual(aux.prompts.count, 2)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        aux.beforeReply = { for await _ in gate.stream { break } }
        session.pollProactiveVoice(now: Date().addingTimeInterval(31))
        try await waitUntil { aux.prompts.count == 3 }
        let update = await set(#"{"enabled":true,"interval_seconds":0}"#)
        XCTAssertTrue(update.contains("同一场景"))
        XCTAssertEqual(session.companionEndDate, end)
        gate.continuation.finish()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(status().contains(#""intervalSeconds":0"#))
        XCTAssertFalse(vm.messages.contains { $0.toText().contains("过时的口播") || $0.toText().contains("nextInSeconds") })
        session.pollProactiveVoice(now: Date().addingTimeInterval(1750))
        XCTAssertEqual(aux.prompts.count, 3)
        XCTAssertEqual(recorder.spokenTexts, ["喝口水吧。"])
        XCTAssertTrue(session.isMuted)
        XCTAssertFalse(vm.messages.contains { $0.toText().contains("intervalSeconds") })
        let invalid = await set(#"{"enabled":true,"intervalSeconds":-1}"#)
        XCTAssertTrue(invalid.contains("至少 5"))
        XCTAssertEqual(session.companionEndDate, end)
        XCTAssertTrue(status().contains(#""quietMode":true"#))
        _ = await set(#"{"enabled":false}"#)
        XCTAssertEqual(pipeline.nearFieldMode, .off)
    }

    func testOrdinarySilenceDoesNotBurnOrHangUpOverWork() {
        let start = Date()
        var clock = VoiceCallPacing(start: start)
        XCTAssertFalse(clock.configure(.init(enabled: true, durationMinutes: 0), now: start))
        XCTAssertTrue(clock.configure(.init(enabled: true, durationMinutes: 45), now: start))
        XCTAssertEqual(clock.companionEnd, start.addingTimeInterval(2700))
        XCTAssertTrue(clock.configure(.init(enabled: false), now: start))
        func tick(_ seconds: TimeInterval, hasWork: Bool = false) -> VoiceCallPacing.Pulse? {
            clock.pulse(now: start.addingTimeInterval(seconds), busy: false, hasWork: hasWork)
        }
        XCTAssertNil(tick(149))
        XCTAssertNil(tick(150, hasWork: true))
        XCTAssertEqual(tick(151), .checkIn)
        clock.interacted(at: start.addingTimeInterval(160), user: false)
        XCTAssertNil(tick(304))
        XCTAssertNil(tick(540, hasWork: true))
        XCTAssertEqual(tick(541), .goodbye)
        clock.interacted(at: start.addingTimeInterval(542), user: true)
        XCTAssertNil(tick(543))
        XCTAssertEqual(tick(692), .checkIn)
    }

    func testMultipleVoiceResultsWaitForBothSpeakersAndDoNotLeakAcrossHangup() async throws {
        let settings = makeIsolatedSettingsStore()
        var preferences = settings.voiceSettings
        preferences.callEngineMode = .codexRealtime
        settings.voiceSettings = preferences
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = MockRealtimeVoiceTransport()
        var instructions = ""
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(), audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(), realtimeTransportFactory: {
                instructions = $0.instructions
                return transport
            }, postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        XCTAssertTrue(instructions.contains("本次语音通话开始"))
        XCTAssertTrue(instructions.contains("set_voice_companion_mode"))
        let work = session.work
        transport.emitUserSpeechStart()
        transport.emitUserDelta("我在说话")
        work.track(id: "mac") { "机票订好了。" }
        work.track(id: "mac") { "不应重复。" }
        work.track(id: "cloud") { "云端没能完成。" }
        try await waitUntil { work.results.count == 2 }
        let expected = work.results
        XCTAssertEqual(Set(expected), ["机票订好了。", "云端没能完成。"])
        session.pollProactiveVoice()
        XCTAssertTrue(transport.injectedContexts.isEmpty)
        transport.emitUserTurn("我在说话")
        transport.emitAssistantDelta("我听到了")
        session.pollProactiveVoice()
        XCTAssertTrue(transport.injectedContexts.isEmpty)
        transport.emitAssistantTurn("我听到了")
        session.pollProactiveVoice()
        try await waitUntil { transport.injectedContexts.count == 1 }
        XCTAssertTrue(transport.injectedContexts[0].text.contains(expected[0]))
        XCTAssertTrue(transport.injectedContexts[0].text.contains("已通话"))
        session.pollProactiveVoice()
        XCTAssertEqual(work.results.count, 1)
        transport.emitAssistantTurn("明白了")
        session.pollProactiveVoice()
        try await waitUntil { transport.injectedContexts.count == 2 }
        XCTAssertTrue(transport.injectedContexts[1].text.contains(expected[1]))
        work.track(id: "local") { nil }
        XCTAssertTrue(work.isActive)
        session.endCall()
        XCTAssertFalse(work.isActive)
        XCTAssertTrue(work.results.isEmpty)
    }

    func testLocalAndCodexCompanionRequestsUseSameArguments() async throws {
        let json = #"{"action":"set_voice_companion_mode","enabled":true,"durationMinutes":45}"#
        XCTAssertEqual(VoiceCallTool.Request.parse(json)?.action, .companion)
        XCTAssertNil(VoiceCompanionRequest.decode(#"{"durationMinutes":45}"#))
        let signaling = makeStubSignalingClient()
        let executor = MockDelegationExecutor()
        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signaling.client, peerEngine: MockPeerEngine(),
            delegationExecutor: executor, instructions: "test"
        )
        var received: VoiceCompanionRequest?
        transport.attach(callbacks: VoiceCallTransportCallbacks(
            onAssistantTextDelta: { _ in }, onAssistantTurnCompleted: {}, onAssistantTurnFailed: { _ in },
            onStatusChanged: { _, _ in }, setCompanion: { received = $0; return "陪伴已开启" }
        ))
        try await transport.start()
        defer { transport.stop() }
        signaling.socket.enqueueIncoming(#"{"type":"delegation.created","item":{"id":"voice-1","target":"client","type":"delegation","content":[{"type":"input_text","text":"set_voice_companion_mode{\"enabled\":true,\"durationMinutes\":45}"}]}}"#)
        try await waitUntil { signaling.socket.sentTexts.contains { $0.contains("陪伴已开启") } }
        XCTAssertEqual(received, VoiceCompanionRequest.decode(json))
        XCTAssertTrue(executor.startedItemIds.isEmpty)
    }

    func testCodexQuietModeMutesOnlyTheOutstandingTimedTurn() async throws {
        let settings = makeIsolatedSettingsStore()
        var prefs = settings.voiceSettings
        prefs.callEngineMode = .codexRealtime
        settings.voiceSettings = prefs
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let signaling = makeStubSignalingClient()
        let peer = MockPeerEngine()
        let transport = CodexRealtimeVoiceTransport(signalingClient: signaling.client, peerEngine: peer,
            delegationExecutor: MockDelegationExecutor(), instructions: "test")
        let session = VoiceCallSession(permissionChecker: GrantedPermissionChecker(), audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(), realtimeTransportFactory: { _ in transport }, postCallDigestEnabled: false)
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        let id = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: id))
        session.setRemoteVolume(0.7)
        _ = await VoiceCallSession.executeSetCompanionTool(#"{"enabled":true}"#,
            conversationID: id, expectedEpoch: epoch, session: session)
        session.pollProactiveVoice(now: Date().addingTimeInterval(11))
        try await waitUntil { signaling.socket.sentTexts.contains { $0.contains("陪伴还剩约") } }
        _ = await VoiceCallSession.executeSetCompanionTool(#"{"enabled":true,"intervalSeconds":0}"#,
            conversationID: id, expectedEpoch: epoch, session: session)
        XCTAssertEqual(peer.volume, 0)
        signaling.socket.enqueueIncoming(#"{"type":"output_transcript.added","item":{"id":"old","text":"迟到"}}"#)
        signaling.socket.enqueueIncoming(#"{"type":"turn.done","turn":{"id":"old","role":"assistant","transcript":"迟到"}}"#)
        try await waitUntil { peer.volume == 0.7 }
        XCTAssertFalse(vm.messages.contains { $0.toText().contains("迟到") })
        signaling.socket.enqueueIncoming(#"{"type":"turn.done","turn":{"id":"u","role":"user","transcript":"在吗"}}"#)
        signaling.socket.enqueueIncoming(#"{"type":"turn.done","turn":{"id":"reply","role":"assistant","transcript":"在的"}}"#)
        try await waitUntil { vm.messages.contains { $0.toText() == "在的" } }
    }

    func testCodexProactiveSpeechUsesSpeakableSessionContextAppend() async throws {
        let signaling = makeStubSignalingClient()
        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signaling.client, peerEngine: MockPeerEngine(),
            delegationExecutor: MockDelegationExecutor(), instructions: "test"
        )
        try await transport.start()
        defer { transport.stop() }
        try await transport.sendProactive("刚才有结果了。")
        let last = try XCTUnwrap(signaling.socket.sentTexts.last)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        XCTAssertEqual(obj["type"] as? String, "session.context.append")
        XCTAssertEqual(obj["channel"] as? String, "speakable")
        let content = try XCTUnwrap(obj["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["type"] as? String, "input_text")
        XCTAssertEqual(content.first?["text"] as? String, "刚才有结果了。")
    }

    func testCompanionRequestDecodingDelegationParsingAndGuidanceStyle() throws {
        // Tolerant JSON decoding for model tool arguments, rejecting malformed types.
        XCTAssertEqual(
            VoiceCompanionRequest.decode(#"{"enabled":"true","duration_minutes":"20","context_hint":"冬夜散步"}"#),
            VoiceCompanionRequest(enabled: true, durationMinutes: 20, contextHint: "冬夜散步")
        )
        XCTAssertNil(VoiceCompanionRequest.decode(#"{"enabled":1}"#))
        XCTAssertNil(VoiceCompanionRequest.decode(#"{"enabled":true,"durationMinutes":1e30}"#))
        XCTAssertNil(VoiceCompanionRequest.decode(#"{"durationMinutes":20}"#))

        // Resilient Codex client-delegation parsing across common model formats.
        let paren = VoiceCompanionRequest.parseDelegationPrompt(#"set_voice_companion_mode({"enabled":true,"duration_minutes":"20","context_hint":"冬夜散步"})"#)
        XCTAssertTrue(paren.matched)
        XCTAssertEqual(paren.request, VoiceCompanionRequest(enabled: true, durationMinutes: 20, contextHint: "冬夜散步"))

        let colon = VoiceCompanionRequest.parseDelegationPrompt(#"`set_voice_companion_mode: {"enabled":true,"durationMinutes":15}`"#)
        XCTAssertTrue(colon.matched)
        XCTAssertEqual(colon.request, VoiceCompanionRequest(enabled: true, durationMinutes: 15, contextHint: nil))

        let bareJson = VoiceCompanionRequest.parseDelegationPrompt(#"{"action":"set_voice_companion_mode","enabled":true,"durationMinutes":35,"contextHint":"夜里写代码"}"#)
        XCTAssertTrue(bareJson.matched)
        XCTAssertEqual(bareJson.request, VoiceCompanionRequest(enabled: true, durationMinutes: 35, contextHint: "夜里写代码"))

        let kv = VoiceCompanionRequest.parseDelegationPrompt(#"voice_call(action="set_voice_companion_mode", enabled=true, durationMinutes=25)"#)
        XCTAssertTrue(kv.matched)
        XCTAssertEqual(kv.request?.enabled, true)
        XCTAssertEqual(kv.request?.durationMinutes, 25)

        let unrelated = VoiceCompanionRequest.parseDelegationPrompt("帮我查明天上海天气")
        XCTAssertFalse(unrelated.matched)
        XCTAssertNil(unrelated.request)
        let status = VoiceCompanionRequest.parseDelegationPrompt(
            #"voice_call: {"action":"status","reason":"set_voice_companion_mode","enabled":true}"#
        )
        XCTAssertFalse(status.matched)
        XCTAssertNil(status.request)

        // Guidance and classic voice_call schema should empower the model clearly without rigid guardrails.
        XCTAssertTrue(VoiceCompanionRequest.guidance.contains("set_voice_companion_mode"))
        XCTAssertTrue(VoiceCompanionRequest.guidance.contains("主动陪伴开关"))
        XCTAssertTrue(VoiceCompanionRequest.guidance.contains("话筒"))
        for rigidPhrase in ["必须调用", "严禁", "严格沿用", "每段约 20–40 秒", "3–5 句"] {
            XCTAssertFalse(VoiceCompanionRequest.guidance.contains(rigidPhrase), "Guidance should avoid rigid rule: \(rigidPhrase)")
        }

        XCTAssertTrue(VoiceCallPromptPolicy.spokenStylePrompt.contains(VoiceCompanionRequest.guidance))
        XCTAssertTrue(VoiceCallPromptPolicy.spokenStylePrompt.contains("set_voice_companion_mode"))
        XCTAssertTrue(VoiceCallTool.description.contains("set_voice_companion_mode"))
        XCTAssertTrue(VoiceCallTool.description.contains("主动陪伴开关"))

        let schemaObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(VoiceCallTool.schema.utf8)) as? [String: Any])
        let props = try XCTUnwrap(schemaObj["properties"] as? [String: [String: Any]])
        XCTAssertNotNil(props["enabled"]?["description"] as? String)
        XCTAssertNotNil(props["durationMinutes"]?["description"] as? String)
        XCTAssertNotNil(props["contextHint"]?["description"] as? String)
    }

    func testCascadedCompanionModeRequiresExplicitToolCallPulsesAfterSilenceAndStopsOnExpiry() async throws {
        let settings = makeVoiceAuxSettings()
        let voice = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Pulse", apiKey: "test", baseUrl: "https://example.invalid/v1",
            modelName: "Pulse", modelId: "gpt-5.4"
        ))
        let defaults = settings.defaults
        let savedID = defaults.string(forKey: TaskModelSlot.voiceModelKey)
        let savedLevel = defaults.string(forKey: TaskModelSlot.voice.key)
        defer {
            defaults.set(savedID, forKey: TaskModelSlot.voiceModelKey)
            defaults.set(savedLevel, forKey: TaskModelSlot.voice.key)
        }
        defaults.set(try XCTUnwrap(voice.models.first).id.description(), forKey: TaskModelSlot.voiceModelKey)
        defaults.set("high", forKey: TaskModelSlot.voice.key)
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .cascaded
        settings.voiceSettings = voicePrefs
        let cloudProfile = TtsEngineProfile(
            id: "companion-test-tts", name: "Companion TTS", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "gpt-4o-mini-tts", voiceId: "coral", speed: 1.0, instructions: "", streaming: true
        )
        settings.upsertTtsProfile(cloudProfile, apiKey: "sk-companion-test", activate: true)

        let ttsRecorder = RecordingCompanionTTS()
        let audioBackend = ImmediateCompanionAudioBackend()
        let ttsPlayer = IOSTTSPlayer(cloudSynthesizer: ttsRecorder, playbackBackend: audioBackend)

        let auxProvider = ScriptedCompanionAuxProvider(responses: [
            "<think>翻一下用户的爱好和记忆</think>外面风大吧，想起你喜欢冬夜散步配爵士乐，今天戴耳机了吗？",
            "对了，上次你还提到想找部轻松的老电影周末看，有想好挑哪一部没？",
            "<think>等一下</think>SILENT", "<think>省略</think>memory_recall"
        ])
        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false,
            auxiliaryTextProvider: auxProvider
        )
        let transport = MockCascadedVoiceTransport(replyText: "好的，外面冷，我陪你聊二十分钟。")
        let hobbyRecord = MemoryRecord(
            id: 1,
            content: "喜欢冬夜散步和听爵士乐",
            scope: .core,
            kind: .user,
            assistantId: "__global__",
            sourceConversationId: nil,
            sourceMessageIds: [],
            supersedesIds: [],
            expiresAt: nil,
            confidence: 0.95,
            pinned: true,
            archived: false,
            createdAt: 1,
            updatedAt: 1,
            lastUsedAt: nil,
            topicTitle: nil,
            memberIds: [],
            lastReinforcedAt: nil
        )
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            ttsPlayer: ttsPlayer,
            transportFactory: { transport },
            postCallDigestEnabled: false,
            memoryRecordsProvider: { [hobbyRecord] },
            allowsGlobalMemoryProvider: { _ in true }
        )

        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        XCTAssertEqual(session.phase, .listening)
        XCTAssertFalse(session.isCompanionModeActive)

        // 1. Ordinary spoken chat without calling set_voice_companion_mode must NOT secretly toggle companion mode via regex.
        session.handleCommittedUserTranscript("陪我聊 20 分钟")
        try await waitUntil { ttsRecorder.spokenTexts.contains { $0.contains("二十分钟") } && session.phase == .listening }
        XCTAssertFalse(session.isCompanionModeActive)
        XCTAssertNil(session.companionEndDate)
        session.pollProactiveVoice(now: Date().addingTimeInterval(15))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(auxProvider.prompts.count, 0)

        // 2. Agent autonomously activates companion mode through the classic voice_call tool.
        let conversationId = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: conversationId))
        let enableReply = await VoiceCallSession.executeTool(
            #"{"action":"set_voice_companion_mode","enabled":true,"durationMinutes":20,"contextHint":"冬夜散步"}"#,
            conversationID: conversationId,
            expectedEpoch: epoch,
            session: session
        )
        XCTAssertTrue(enableReply.contains("20 分钟"))
        XCTAssertTrue(session.isCompanionModeActive)
        let endAfterStart = try XCTUnwrap(session.companionEndDate)
        XCTAssertGreaterThan(endAfterStart.timeIntervalSinceNow, 19 * 60)
        XCTAssertLessThanOrEqual(endAfterStart.timeIntervalSinceNow, 20.5 * 60)

        // 3. Before 10s silence: no proactive generation yet.
        let t0 = Date()
        session.pollProactiveVoice(now: t0.addingTimeInterval(8))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(auxProvider.prompts.count, 0)

        // 4. After >= 10s user silence: automatically generates proactive topic with memory & strips <think>, then speaks via TTS.
        session.pollProactiveVoice(now: t0.addingTimeInterval(11))
        try await waitUntil {
            auxProvider.prompts.count == 1
                && ttsRecorder.spokenTexts.contains { $0.contains("冬夜散步") }
                && session.phase == .listening
        }
        XCTAssertEqual(auxProvider.lastModel, "gpt-5.4")
        XCTAssertEqual(auxProvider.lastLevel, .high)
        XCTAssertTrue(auxProvider.prompts[0].contains("喜欢冬夜散步和听爵士乐"))
        XCTAssertTrue(auxProvider.prompts[0].contains("陪伴还剩约"))
        XCTAssertFalse(ttsRecorder.spokenTexts.joined().contains("<think>"))
        XCTAssertTrue(vm.messages.contains { $0.toText().contains("爵士乐") })

        // 5. Continued silence triggers the next proactive turn and plays via TTS.
        session.pollProactiveVoice(now: t0.addingTimeInterval(22))
        try await waitUntil {
            auxProvider.prompts.count == 2
                && ttsRecorder.spokenTexts.contains { $0.contains("老电影") }
                && session.phase == .listening
        }

        let spokenBeforeSilence = ttsRecorder.spokenTexts
        for count in 3...4 {
            let tick = t0.addingTimeInterval(Double(count * 11))
            session.pollProactiveVoice(now: tick)
            session.pollProactiveVoice(now: tick)
            try await waitUntil { auxProvider.prompts.count == count }
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(ttsRecorder.spokenTexts, spokenBeforeSilence)
        }

        // 6. Agent extends and then exits companion mode without hanging up.
        let extendReply = await VoiceCallSession.executeTool(
            #"{"action":"set_voice_companion_mode","enabled":true,"durationMinutes":10}"#,
            conversationID: conversationId,
            expectedEpoch: epoch,
            session: session
        )
        XCTAssertTrue(extendReply.contains("陪伴已开启"))
        let extendedEnd = try XCTUnwrap(session.companionEndDate)
        XCTAssertEqual(extendedEnd.timeIntervalSince(endAfterStart), 600, accuracy: 2)

        let exitReply = await VoiceCallSession.executeTool(
            #"{"action":"set_voice_companion_mode","enabled":false}"#,
            conversationID: conversationId,
            expectedEpoch: epoch,
            session: session
        )
        XCTAssertTrue(exitReply.contains("已退出陪伴"))
        XCTAssertFalse(session.isCompanionModeActive)
        XCTAssertNil(session.companionEndDate)
        XCTAssertTrue(session.isActive)

        // 7. Re-enable and expire: speaks farewell via TTS and ends call, stopping further proactive generation.
        _ = await VoiceCallSession.executeTool(
            #"{"action":"set_voice_companion_mode","enabled":true,"durationMinutes":15}"#,
            conversationID: conversationId,
            expectedEpoch: epoch,
            session: session
        )
        let expiryEnd = try XCTUnwrap(session.companionEndDate)
        session.pollProactiveVoice(now: expiryEnd.addingTimeInterval(5))
        try await waitUntil { !session.isActive && ttsRecorder.spokenTexts.contains { $0.contains("说好的时间到了") } }
        XCTAssertFalse(session.isCompanionModeActive)
        XCTAssertEqual(auxProvider.prompts.count, 4)
        XCTAssertTrue(auxProvider.maxTokensHistory.allSatisfy { $0 == nil })
    }

    func testBackgroundCompanionToolsSurviveCatalogRefreshWithoutAddingHiddenTools() {
        let names = [VoiceCallTool.name, VoiceCompanionRequest.name, VoiceCompanionRequest.statusToolName]
        let restored = IOSChatBackgroundGenerationCoordinator.rehydratedVisibleTools(
            names: names, legacyTools: [], additionalDeclarations: []
        )
        XCTAssertEqual(restored.map(\.name), names)
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: names, handoffVisibleTools: restored
        )
        XCTAssertEqual(Set(bridge.visibleTools().map(\.name)).subtracting(["tool_search"]), Set(names))
        let limited = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: [VoiceCompanionRequest.statusToolName], handoffVisibleTools: restored
        )
        XCTAssertEqual(limited.fullToolDeclarations().map(\.name).filter { $0 != "tool_search" }, [VoiceCompanionRequest.statusToolName])
    }

    func testCompanionSpeechReachesStoryEndingAndStaysBoundToOriginalCall() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let settings = makeIsolatedSettingsStore()
        var prefs = settings.voiceSettings
        prefs.callEngineMode = .cascaded
        settings.voiceSettings = prefs
        let configured = settings.addProvider(IosSettingsMutations.shared.buildOpenAIProvider(
            name: "Test", apiKey: "test", baseUrl: "https://example.test/v1", modelName: "Test", modelId: "test"
        ))
        settings.setCurrentChatModelId(try XCTUnwrap(configured.models.first).id.description())
        let profile = TtsEngineProfile(
            id: "story", name: "Story", provider: .openaiCompatible, baseUrl: "https://example.test/v1",
            apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil, model: "tts", voiceId: "coral",
            speed: 1, instructions: "", streaming: true
        )
        settings.upsertTtsProfile(profile, apiKey: "test", activate: true)
        let provider = IOSChatProgressStreamingProvider()
        let db = IosDatabaseFactory.shared.createDatabase(atFilePath: directory.appendingPathComponent("runs.db").path)
        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings,
            searchTransport: IOSForegroundNoopSearchTransport(),
            auxiliaryTextProvider: IOSChatScriptedStreamingProvider(streams: []), agentRuntimeDao: db.agentRuntimeDao()
        )
        vm.conversationStore = store
        vm.kernelTextProviderOverrideForTesting = provider
        vm.reloadFromStore()
        let tts = RecordingCompanionTTS()
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(), audioPipeline: NoopAudioPipeline(), cuePlayer: NoopCuePlayer(),
            ttsPlayer: IOSTTSPlayer(cloudSynthesizer: tts, playbackBackend: ImmediateCompanionAudioBackend()),
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        let id = try XCTUnwrap(vm.currentConversationId?.toHexDashString())
        let epoch = try XCTUnwrap(session.toolEpoch(for: id))
        let start = Int64(try XCTUnwrap(session.callStartedAt).timeIntervalSince1970 * 1000)
        XCTAssertNil(session.toolEpoch(for: id, runStartedAt: start - 1))
        XCTAssertEqual(session.toolEpoch(for: id, runStartedAt: start), epoch)
        session.handleCommittedUserTranscript("陪我聊二十分钟，讲个故事吧")
        try await waitUntil(timeoutMs: 5000) { provider.callCount == 1 }
        let tools = try XCTUnwrap(provider.capturedParams.first).tools.map(\.name)
        XCTAssertTrue(tools.contains(VoiceCompanionRequest.name))
        XCTAssertTrue(tools.contains(VoiceCompanionRequest.statusToolName))
        _ = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":true,"durationMinutes":20,"contextHint":"灯塔"}"#,
            conversationID: id, expectedEpoch: epoch, session: session
        )
        let story = "海面上起了雾。船长点亮了灯。" + String(repeating: "白帆在海风中缓缓地前行。", count: 12) + "终于看到了灯塔。"
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText(story)))
        provider.finishRound()
        try await waitUntil(timeoutMs: 5000) { !tts.spokenTexts.isEmpty && session.phase == .listening }
        XCTAssertTrue(tts.spokenTexts.joined().contains("终于看到了灯塔"))
        // Ordinary voice calls also speak pure prose (>130 chars) in full without silent truncation.
        let ordinaryProse = VoiceDualTrackFormatter.format(story, producedVisibleTimelineReply: false)
        XCTAssertFalse(ordinaryProse.hasRichScreenContent)
        XCTAssertTrue(ordinaryProse.spokenSummary.contains("终于看到了灯塔"))
        let codeReply = "给你写好示例了。\n```swift\nprint(\"hello\")\n```"
        let codeSpeech = VoiceDualTrackFormatter.format(codeReply, producedVisibleTimelineReply: true, speakFullProse: true)
        XCTAssertTrue(codeSpeech.hasRichScreenContent)
        XCTAssertTrue(codeSpeech.spokenSummary.contains("完整代码我发在对话里了"))

        // End-to-end ordinary (non-companion) user-reply turn speaks long pure prose completely.
        _ = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":false}"#, conversationID: id, expectedEpoch: epoch, session: session
        )
        XCTAssertFalse(session.isCompanionModeActive)
        let priorCount = tts.spokenTexts.count
        let ordinaryLongReply = "我刚听懂你的意思了。先把核心背景讲清楚，" + String(repeating: "这部分逻辑其实环环相扣，得把前后两步连起来看才不会误解。", count: 6) + "最后这一步就是整个问题的关键收尾。"
        XCTAssertGreaterThan(ordinaryLongReply.count, VoiceDualTrackFormatter.defaultMaxSpokenChars)
        session.handleCommittedUserTranscript("你把刚才那段完整跟我讲讲")
        try await waitUntil(timeoutMs: 5000) { provider.callCount == 2 }
        provider.emit(IOSChatForegroundFixtures.streamChunk(delta: IOSChatForegroundFixtures.assistantText(ordinaryLongReply)))
        provider.finishRound()
        try await waitUntil(timeoutMs: 5000) { tts.spokenTexts.count > priorCount && session.phase == .listening }
        let ordinarySpoken = tts.spokenTexts.dropFirst(priorCount).joined()
        XCTAssertTrue(ordinarySpoken.contains("最后这一步就是整个问题的关键收尾"))
        XCTAssertFalse(ordinarySpoken.contains("对话里"))
        _ = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":true,"durationMinutes":20,"contextHint":"灯塔"}"#,
            conversationID: id, expectedEpoch: epoch, session: session
        )
        let setStep = ChatToolStepModel(tool: UIMessagePart.Tool(
            toolCallId: "c1", toolName: VoiceCompanionRequest.name,
            input: #"{"enabled":true,"durationMinutes":20}"#, output: [],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        ))
        XCTAssertEqual(setStep.title, "调整语音陪伴")
        XCTAssertNil(setStep.detail)
        let statusStep = ChatToolStepModel(tool: UIMessagePart.Tool(
            toolCallId: "c2", toolName: VoiceCompanionRequest.statusToolName,
            input: "{}", output: [],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        ))
        XCTAssertEqual(statusStep.title, "查看陪伴状态")
        XCTAssertNil(statusStep.detail)
        XCTAssertEqual(session.toolEpoch(for: vm.currentConversationId?.toHexDashString()), epoch)

        for (caller, token) in [(nil, epoch), (id, epoch - 1), ("unrelated", epoch), (id, nil)] as [(String?, Int?)] {
            let status = await VoiceCallSession.executeTool(
                #"{"action":"status"}"#, conversationID: caller, expectedEpoch: token, session: session
            )
            XCTAssertFalse(status.contains("灯塔"))
            let direct = VoiceCallSession.executeGetCompanionStatusTool(
                conversationID: caller, expectedEpoch: token, session: session
            )
            XCTAssertFalse(direct.contains("灯塔"))
            let denied = await VoiceCallSession.executeSetCompanionTool(
                #"{"enabled":false}"#, conversationID: caller, expectedEpoch: token, session: session
            )
            XCTAssertTrue(denied.contains(#""ok":false"#))
            XCTAssertTrue(session.isCompanionModeActive)
        }
    }

    func testSpecialistVoiceToolControlsOnlyItsOwnCall() async throws {
        let settings = makeIsolatedSettingsStore()
        let bots = SpecialistBotStore(storageURL: nil, userDefaults: settings.defaults)
        let bot = try bots.create(name: "健康助手", instructions: "负责健康")
        let id = try XCTUnwrap(IOSOrchestrationLaunchPolicy.parseKotlinUuid(bot.conversationId))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let main = try XCTUnwrap(store.currentConversationID?.toHexDashString())
        await store.ensureAndSelectConversation(id: id)
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults),
                               sharedSettings: settings, autoGenerateResponses: false)
        vm.conversationStore = store
        vm.reloadFromStore()
        let botState = vm.currentRun.state
        let params = vm.makeTextGenerationParams(state: botState, specialistBotStore: bots)
        XCTAssertTrue(params.tools.contains { $0.name == VoiceCallTool.name })
        let catalog = try XCTUnwrap(botState.toolExposureBridge).fullToolDeclarations().map(\.name)
        XCTAssertFalse(catalog.contains(AgentSoulToolCatalog.updateToolName))
        XCTAssertFalse(catalog.contains(BotCollaborationToolCatalog.createToolName))
        let child = vm.runRegistry.current(for: KotlinUuid.companion.random()).state
        child.isOrchestratedChild = true
        _ = vm.makeTextGenerationParams(state: child, specialistBotStore: bots)
        XCTAssertFalse(try XCTUnwrap(child.toolExposureBridge).fullToolDeclarations().contains { $0.name == VoiceCallTool.name })
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(), audioPipeline: NoopAudioPipeline(), cuePlayer: NoopCuePlayer(),
            transportFactory: { MockCascadedVoiceTransport(replyText: "") },
            specialistBotStore: bots, postCallDigestEnabled: false
        )
        await session.startInChat(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        XCTAssertEqual(session.agentDisplayName, bot.name)
        let epoch = try XCTUnwrap(session.toolEpoch(for: bot.conversationId))
        func execute(_ input: String, as caller: String) async -> String {
            await VoiceCallSession.executeTool(input, conversationID: caller, expectedEpoch: epoch, session: session)
        }
        let status = #"{"action":"status"}"#
        let start = #"{"action":"start"}"#
        let end = #"{"action":"end","immediate":true}"#
        let owned = await execute(status, as: bot.conversationId)
        XCTAssertEqual(ChatToolCallParsing.jsonObject(owned)?["conversation_id"] as? String, bot.conversationId)
        let hidden = await execute(status, as: main)
        XCTAssertEqual(ChatToolCallParsing.jsonObject(hidden)?["in_call"] as? Bool, false)
        XCTAssertTrue(ChatToolCallParsing.jsonObject(hidden)?["conversation_id"] is NSNull)
        for action in [start, end] {
            let result = await execute(action, as: main)
            XCTAssertEqual(VoiceCallTool.resultStatus(result), "busy_in_other_conversation")
        }
        let denied = await execute(#"{"action":"set_voice_companion_mode","enabled":true}"#, as: main)
        XCTAssertEqual(VoiceCallTool.resultStatus(denied), "invalid_companion_request")
        XCTAssertFalse(session.isCompanionModeActive)
        let duplicate = await execute(start, as: bot.conversationId)
        XCTAssertEqual(VoiceCallTool.resultStatus(duplicate), "already_active")
        let ended = await execute(end, as: bot.conversationId)
        XCTAssertEqual(VoiceCallTool.resultStatus(ended), "ended")
        XCTAssertFalse(session.isActive)
    }

    func testStandardVoiceExposesFirstClassCompanionToolsAndReportsRealStatus() async throws {
        let settings = makeIsolatedSettingsStore()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .cascaded
        settings.voiceSettings = voicePrefs

        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false
        )
        let beforeToolNames = Set(vm.currentToolDeclarationNames())
        XCTAssertFalse(beforeToolNames.contains(VoiceCompanionRequest.name))
        XCTAssertFalse(beforeToolNames.contains(VoiceCompanionRequest.statusToolName))

        let transport = MockCascadedVoiceTransport(replyText: "好呀，我打开陪聊了。")
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            transportFactory: { transport },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }

        let activeToolNames = Set(vm.currentToolDeclarationNames())
        XCTAssertTrue(activeToolNames.contains(VoiceCompanionRequest.name))
        XCTAssertTrue(activeToolNames.contains(VoiceCompanionRequest.statusToolName))

        let conversationId = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: conversationId))

        // Status before enabling companion mode
        let initialStatusRaw = VoiceCallSession.executeGetCompanionStatusTool(
            conversationID: conversationId, expectedEpoch: epoch, session: session
        )
        let initialStatus = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(initialStatusRaw.utf8)) as? [String: Any])
        XCTAssertEqual(initialStatus["ok"] as? Bool, true)
        XCTAssertEqual(initialStatus["in_call"] as? Bool, true)
        XCTAssertEqual(initialStatus["companion_active"] as? Bool, false)
        XCTAssertTrue(initialStatus["remaining_minutes"] is NSNull)

        let voiceStatusBeforeRaw = await VoiceCallSession.executeTool(
            #"{"action":"status"}"#, conversationID: conversationId, expectedEpoch: epoch, session: session
        )
        let voiceStatusBefore = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(voiceStatusBeforeRaw.utf8)) as? [String: Any])
        XCTAssertEqual(voiceStatusBefore["companion_active"] as? Bool, false)

        // Enable companion mode via top-level set_voice_companion_mode tool
        let enableRaw = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":true,"durationMinutes":20,"contextHint":"听故事"}"#,
            conversationID: conversationId, expectedEpoch: epoch, session: session
        )
        let enableObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(enableRaw.utf8)) as? [String: Any])
        XCTAssertEqual(enableObj["ok"] as? Bool, true)
        XCTAssertEqual(enableObj["companion_active"] as? Bool, true)
        XCTAssertEqual(enableObj["remaining_minutes"] as? Int, 20)
        XCTAssertEqual(enableObj["context_hint"] as? String, "听故事")
        XCTAssertTrue(session.isCompanionModeActive)

        // Both get_voice_companion_status and voice_call(status) reflect active state
        let activeStatusRaw = VoiceCallSession.executeGetCompanionStatusTool(
            conversationID: conversationId, expectedEpoch: epoch, session: session
        )
        let activeStatus = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(activeStatusRaw.utf8)) as? [String: Any])
        XCTAssertEqual(activeStatus["in_call"] as? Bool, true)
        XCTAssertEqual(activeStatus["companion_active"] as? Bool, true)
        XCTAssertEqual(activeStatus["remaining_minutes"] as? Int, 20)
        XCTAssertEqual(activeStatus["context_hint"] as? String, "听故事")

        let voiceStatusActiveRaw = await VoiceCallSession.executeTool(
            #"{"action":"status"}"#, conversationID: conversationId, expectedEpoch: epoch, session: session
        )
        let voiceStatusActive = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(voiceStatusActiveRaw.utf8)) as? [String: Any])
        XCTAssertEqual(voiceStatusActive["companion_active"] as? Bool, true)
        XCTAssertEqual(voiceStatusActive["companion_remaining_minutes"] as? Int, 20)
        XCTAssertEqual(voiceStatusActive["companion_context_hint"] as? String, "听故事")

        // Disable companion mode via top-level tool
        let disableRaw = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":false}"#,
            conversationID: conversationId, expectedEpoch: epoch, session: session
        )
        let disableObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(disableRaw.utf8)) as? [String: Any])
        XCTAssertEqual(disableObj["ok"] as? Bool, true)
        XCTAssertEqual(disableObj["companion_active"] as? Bool, false)
        XCTAssertFalse(session.isCompanionModeActive)

        session.endCall()
        let afterEndToolNames = Set(vm.currentToolDeclarationNames())
        XCTAssertFalse(afterEndToolNames.contains(VoiceCompanionRequest.name))
        XCTAssertFalse(afterEndToolNames.contains(VoiceCompanionRequest.statusToolName))
        XCTAssertFalse(afterEndToolNames.contains(VoiceSendToChatRequest.name))
    }

    func testSendToChatToolExposedOnlyInCallWritesVisibleMessageRejectsStaleEpochAndHidesCapsuleJson() async throws {
        let settings = makeIsolatedSettingsStore()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .cascaded
        settings.voiceSettings = voicePrefs
        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false
        )
        let conversationId = vm.currentConversationId?.toHexDashString()

        XCTAssertFalse(Set(vm.currentToolDeclarationNames()).contains(VoiceSendToChatRequest.name))
        let idleRaw = await VoiceCallSession.executeSendToChatTool(
            #"{"content":"https://swift.org"}"#,
            conversationID: conversationId,
            expectedEpoch: 1,
            session: VoiceCallSession(
                permissionChecker: GrantedPermissionChecker(),
                audioPipeline: NoopAudioPipeline(),
                cuePlayer: NoopCuePlayer(),
                transportFactory: { MockCascadedVoiceTransport(replyText: "好。") },
                postCallDigestEnabled: false
            )
        )
        XCTAssertTrue(idleRaw.contains(#""ok":false"#))
        XCTAssertTrue(idleRaw.contains(#""status":"not_in_call""#))

        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            transportFactory: { MockCascadedVoiceTransport(replyText: "已经发在对话里了。") },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }

        XCTAssertTrue(Set(vm.currentToolDeclarationNames()).contains(VoiceSendToChatRequest.name))
        let restored = IOSChatBackgroundGenerationCoordinator.rehydratedVisibleTools(
            names: [VoiceSendToChatRequest.name], legacyTools: [], additionalDeclarations: []
        )
        XCTAssertEqual(restored.map(\.name), [VoiceSendToChatRequest.name])
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: [VoiceSendToChatRequest.name], handoffVisibleTools: restored
        )
        XCTAssertTrue(Set(bridge.visibleTools().map(\.name)).contains(VoiceSendToChatRequest.name))

        let epoch = try XCTUnwrap(session.toolEpoch(for: conversationId))
        let revisionBefore = vm.messageRevision
        let sendRaw = await VoiceCallSession.executeSendToChatTool(
            #"{"title":"Swift 6 文档","content":"官方文档见 [Swift.org](https://swift.org/documentation/)"}"#,
            conversationID: conversationId,
            expectedEpoch: epoch,
            session: session
        )
        let sendObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sendRaw.utf8)) as? [String: Any])
        XCTAssertEqual(sendObj["ok"] as? Bool, true)
        XCTAssertEqual(sendObj["status"] as? String, "sent_to_chat")
        XCTAssertEqual(sendObj["visible"] as? Bool, true)
        let messageId = try XCTUnwrap(sendObj["message_id"] as? String)
        XCTAssertGreaterThan(vm.messageRevision, revisionBefore)

        let appended = try XCTUnwrap(vm.messages.first { ChatMessageProjector.messageId(for: $0) == messageId })
        XCTAssertEqual(appended.role, MessageRole.assistant)
        XCTAssertTrue(ChatMessageProjector.isVisibleInTimeline(appended))
        XCTAssertFalse(ChatMessageProjector.isVoiceCallTranscript(appended))
        let textPart = try XCTUnwrap(appended.parts.first as? UIMessagePart.Text)
        XCTAssertEqual(
            IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: ChatVoiceCallMetadata.kindKey),
            ChatVoiceCallMetadata.visibleResultKind
        )
        XCTAssertTrue(textPart.text.contains("Swift 6 文档"))
        XCTAssertTrue(textPart.text.contains("https://swift.org/documentation/"))

        // Reject stale epoch, unrelated conversation, nil epoch, and empty content without appending.
        let countAfterSuccess = vm.messages.count
        for (caller, token, payload) in [
            (conversationId, epoch - 1, #"{"content":"stale"}"#),
            ("other-conversation", epoch, #"{"content":"wrong conv"}"#),
            (conversationId, nil, #"{"content":"nil epoch"}"#),
            (conversationId, epoch, #"{"content":"   "}"#),
        ] as [(String?, Int?, String)] {
            let denied = await VoiceCallSession.executeSendToChatTool(
                payload, conversationID: caller, expectedEpoch: token, session: session
            )
            XCTAssertTrue(denied.contains(#""ok":false"#), "Expected failure for \(payload)")
        }
        XCTAssertEqual(vm.messages.count, countAfterSuccess)

        // Capsule UI hides raw JSON and shows concise Chinese status.
        let pendingStep = ChatToolStepModel(tool: UIMessagePart.Tool(
            toolCallId: "stc-1",
            toolName: VoiceSendToChatRequest.name,
            input: #"{"title":"资料","content":"https://example.com"}"#,
            output: [],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        ))
        XCTAssertEqual(pendingStep.title, "发送内容到对话")
        XCTAssertNil(pendingStep.detail)

        let doneStep = ChatToolStepModel(tool: UIMessagePart.Tool(
            toolCallId: "stc-2",
            toolName: VoiceSendToChatRequest.name,
            input: #"{"title":"资料","content":"https://example.com"}"#,
            output: [UIMessagePart.Text(text: sendRaw, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        ))
        let failed = ChatToolStepModel(tool: UIMessagePart.Tool(
            toolCallId: "stc-denied", toolName: VoiceSendToChatRequest.name, input: "{}",
            output: [UIMessagePart.Text(text: VoiceCallTool.result("stale_call", ok: false), metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        ))
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.title, "未能发到对话")
        XCTAssertEqual(doneStep.title, "已发到对话")
        XCTAssertNil(doneStep.detail)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName(VoiceSendToChatRequest.name, input: "{}"), .sideEffect)

        session.endCall()
        XCTAssertFalse(Set(vm.currentToolDeclarationNames()).contains(VoiceSendToChatRequest.name))
    }

    func testSendToChatCommitsLongContentOnlyToBoundConversationAndRejectsFailedSave() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults),
                               sharedSettings: settings, autoGenerateResponses: false)
        vm.conversationStore = store
        vm.reloadFromStore()
        let owner = vm.currentRun.state
        let id = try XCTUnwrap(owner.conversationId)
        _ = await store.newConversation()
        vm.reloadFromStore()
        XCTAssertNotEqual(vm.currentConversationId, id)

        let content = String(repeating: "很长的资料", count: 4096) + " https://example.test/end"
        let sent = await vm.appendVisibleVoiceCallMessage(
            content: content, title: "  资料  ", voiceCallId: "call", in: owner
        )
        XCTAssertNotNil(sent)
        XCTAssertTrue(vm.messages.isEmpty)
        await store.selectConversation(id: id)
        vm.reloadFromStore()
        let visible = vm.messages.filter(ChatMessageProjector.isVisibleInTimeline)
        XCTAssertEqual(visible.map(ChatMessageProjector.messageId(for:)), [try XCTUnwrap(sent)])
        XCTAssertEqual((visible.first?.parts.first as? UIMessagePart.Text)?.text, "**资料**\n\n" + content)

        // Remove the isolated test conversation to force a rejected write on the old owner.
        let deleted = await store.deleteConversation(id: id)
        XCTAssertTrue(deleted)
        let rejected = await vm.appendVisibleVoiceCallMessage(content: "不能发出", voiceCallId: "call", in: owner)
        XCTAssertNil(rejected)
        XCTAssertFalse(owner.messages.contains { $0.toText() == "不能发出" })
    }

    func testCloudMainVoiceDoesNotClaimLocalSendAsCloudDelivery() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults),
                               sharedSettings: settings, autoGenerateResponses: false)
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(), audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(), transportFactory: { MockCascadedVoiceTransport(replyText: "好。") },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings, isCloudMainDialogueActive: true)
        defer { session.endCall() }
        let owner = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: owner))
        let result = await VoiceCallSession.executeSendToChatTool(
            #"{"content":"仅限云端会话"}"#, conversationID: owner, expectedEpoch: epoch, session: session
        )
        XCTAssertTrue(result.contains(#""visible":false"#))
        XCTAssertTrue(vm.messages.filter(ChatMessageProjector.isVisibleInTimeline).isEmpty)
    }

    func testRemoteVoiceReplyShowsRichContentVisiblyAndNeverFalselyClaimsChatForPlainSpeech() throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false
        )
        let callId = "remote-call-1"

        // The gateway's own result must remain the sole visible copy.
        let text = "查到了 Swift 6 迁移指南，详见 [迁移指南](https://swift.org/migration/)。"
        let gatewayMessage = ChatCrossDeviceAttributionMetadata.makeMessage(
            dedupeKey: "result:cloud:voice-request", text: text, sourceLabel: "云端"
        )
        vm.currentRun.state.messages.append(gatewayMessage)
        let richSpoken = CascadedVoiceCallTransport.recordRemoteVoiceReply(
            text: text, producedVisibleTimelineReply: true,
            host: "云端", voiceCallId: callId, viewModel: vm, conversation: vm.currentRun.state
        )
        XCTAssertEqual(vm.messages.filter(ChatMessageProjector.isVisibleInTimeline).map(\.id), [gatewayMessage.id])
        XCTAssertEqual(ChatVoiceCallMetadata.transcriptEntries(forCallId: callId, in: vm.messages).map(\.text), [text])
        XCTAssertTrue(richSpoken.contains("对话里"))

        // Plain spoken remote reply stays hidden in transcript and NEVER falsely claims it was sent to chat.
        let plainSpoken = CascadedVoiceCallTransport.recordRemoteVoiceReply(
            text: "明天北京天气晴朗，最高气温二十二度，适合出门散步。",
            producedVisibleTimelineReply: true,
            host: "Mac",
            voiceCallId: callId,
            viewModel: vm,
            conversation: vm.currentRun.state
        )
        let plainMessage = try XCTUnwrap(vm.messages.last)
        XCTAssertFalse(ChatMessageProjector.isVisibleInTimeline(plainMessage))
        XCTAssertTrue(ChatMessageProjector.isVoiceCallTranscript(plainMessage))
        XCTAssertFalse(plainSpoken.contains("对话里"))
        XCTAssertFalse(plainSpoken.contains("发在屏幕"))

        // A rich reply without a matching timeline row must not generate a delivery claim.
        let fallbackSpoken = CascadedVoiceCallTransport.recordRemoteVoiceReply(
            text: "链接在这里：https://example.com/report",
            producedVisibleTimelineReply: false,
            host: "云端",
            voiceCallId: nil,
            viewModel: nil,
            conversation: vm.currentRun.state
        )
        XCTAssertFalse(fallbackSpoken.contains("对话里"))
    }

    func testVoiceCallPromptsResolveDualTrackContradictionAndGuideSendToChat() {
        let spokenPrompt = VoiceCallPromptPolicy.spokenStylePrompt
        XCTAssertFalse(spokenPrompt.contains("禁止念出或输出 Markdown"))
        XCTAssertTrue(spokenPrompt.contains(VoiceSendToChatRequest.name))
        XCTAssertTrue(spokenPrompt.contains("严禁未实际发送就口头声称"))

        let geminiPrompt = CodexRealtimePromptBuilder.buildInstructions(
            persona: CodexRealtimePersonaContext(displayName: "Amber"), directSendToChat: true
        )
        XCTAssertTrue(geminiPrompt.contains("直接调用 `send_to_chat`"))
        XCTAssertFalse(geminiPrompt.contains("必须发起 client 委派"))
        let codexPrompt = CodexRealtimePromptBuilder.buildInstructions(agentName: "Amber")
        XCTAssertTrue(codexPrompt.contains(VoiceSendToChatRequest.name))
        XCTAssertTrue(codexPrompt.contains("必须发起 client 委派"))
        XCTAssertTrue(codexPrompt.contains("严禁没有发起主脑委派并收到回传确认就口头声称"))
    }

    func testLocalVoiceRichReplyFlipsTranscriptToVisibleOnFinishAndPreservesSendToChatMessage() async throws {
        let settings = makeIsolatedSettingsStore()
        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false
        )
        let callId = "local-call-flip"
        let model = Model(
            modelId: "test-model", displayName: "Test", id: KotlinUuid.companion.random(),
            type: .chat, customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [], abilities: [],
            tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil
        )
        let provider = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(), enabled: true, name: "Test", models: [model],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""), builtIn: false,
            descriptionText: nil, shortDescriptionText: nil, apiKey: "k", baseUrl: "https://example.test/v1",
            chatCompletionsPath: "/chat/completions", useResponseApi: false, authMode: .apiKey, brand: .generic
        )
        let params = TextGenerationParams(
            model: model, temperature: nil, topP: nil, maxTokens: nil,
            tools: [], reasoningLevel: .off, customHeaders: [], customBody: []
        )
        let anchor = try XCTUnwrap(vm.appendRealtimeVoiceTranscriptMessage(
            role: .user, text: "发给我", voiceCallId: callId, in: vm.currentRun.state
        ))
        let slot = ChatAsyncTaskSlot(
            slotId: "slot-1", conversationId: vm.currentConversationId,
            inputDigest: "d", anchorUserMessageId: anchor, phoneControlUserInitiated: false,
            providerSetting: provider, params: params, toolExposureBridge: nil,
            recipeCatalogSnapshot: nil, baselineMessages: vm.messages
        )
        slot.voiceCallId = callId

        let messageId = KotlinUuid.companion.random()
        let richText = "查到了详细文档：[Swift 文档](https://swift.org/documentation/)"
        let streamingMsg = UIMessage(
            id: messageId, role: .assistant, parts: [UIMessagePart.Text(text: richText, metadata: nil)],
            annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: nil,
            modelId: nil, usage: nil, translation: nil
        )
        let streamingDecorated = slot.conversationMessage(for: streamingMsg)
        XCTAssertFalse(ChatMessageProjector.isVisibleInTimeline(streamingDecorated))

        let cache = NativeTimelineProjectionCache()
        let renderStore = ChatRenderStateStore()
        let streamingProjection = cache.projection(
            messages: [streamingDecorated], event: .assistantStreamDelta,
            sourceRevision: 1, startIndex: 0,
            configurationIssue: nil, isGenerationActive: true, isLoading: true,
            isRecognizingImages: false, contextCompactState: .idle, contextCompactBoundaries: [],
            viewportState: ChatViewportState(), displaySettingSignature: 0,
            generativeUiSettingSignature: 0, renderStateRevision: 0,
            reasoningLevelLabel: nil, streamedMessageIDs: [], liveTaskTailIDs: [],
            renderStateStore: renderStore, variantInfoProvider: { _ in nil },
            contentHashProvider: { _, _ in 0 }
        )
        XCTAssertEqual(streamingProjection.entries.filter { $0.kind == .message }.count, 0)

        let finishedMsg = UIMessage(
            id: messageId, role: .assistant, parts: [UIMessagePart.Text(text: richText, metadata: nil)],
            annotations: [], createdAt: streamingMsg.createdAt, finishedAt: chatNowLocalDateTime(),
            modelId: nil, usage: nil, translation: nil
        )
        let finishedDecorated = slot.conversationMessage(for: finishedMsg)
        XCTAssertTrue(ChatMessageProjector.isVisibleInTimeline(finishedDecorated))
        let finishedProjection = cache.projection(
            messages: [finishedDecorated], event: .toolResultAppended,
            sourceRevision: 2, startIndex: 0,
            configurationIssue: nil, isGenerationActive: false, isLoading: false,
            isRecognizingImages: false, contextCompactState: .idle, contextCompactBoundaries: [],
            viewportState: ChatViewportState(), displaySettingSignature: 0,
            generativeUiSettingSignature: 0, renderStateRevision: 0,
            reasoningLevelLabel: nil, streamedMessageIDs: [], liveTaskTailIDs: [],
            renderStateStore: renderStore, variantInfoProvider: { _ in nil },
            contentHashProvider: { _, _ in 0 }
        )
        XCTAssertEqual(finishedProjection.entries.filter { $0.kind == .message }.count, 1)

        // When send_to_chat appended a visible message mid-turn, splicing the short spoken reply preserves it
        // and leaves the spoken confirmation intact without truncation or duplication.
        let appendedID = await vm.appendVisibleVoiceCallMessage(
            content: "完整链接：https://swift.org",
            title: "参考链接",
            voiceCallId: callId,
            in: vm.currentRun.state
        )
        let visibleId = try XCTUnwrap(appendedID)
        let shortSpoken = UIMessage(
            id: KotlinUuid.companion.random(), role: .assistant,
            parts: [UIMessagePart.Text(text: "好的，我已经把完整链接放到对话里了。", metadata: nil)],
            annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(),
            modelId: nil, usage: nil, translation: nil
        )
        let receipt = VoiceCallTool.result("sent_to_chat", fields: ["visible": true, "message_id": visibleId])
        let tool = UIMessagePart.Tool(
            toolCallId: "deliver", toolName: VoiceSendToChatRequest.name,
            input: #"{"title":"参考链接","content":"完整链接：https://swift.org"}"#,
            output: [UIMessagePart.Text(text: receipt, metadata: nil)],
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        )
        let step = UIMessage(
            id: KotlinUuid.companion.random(), role: .assistant, parts: [tool],
            annotations: [], createdAt: chatNowLocalDateTime(), finishedAt: chatNowLocalDateTime(),
            modelId: nil, usage: nil, translation: nil
        )
        for _ in 0..<2 {
            vm.spliceTaskTranscript(slot.baselineMessages + [step, shortSpoken], for: slot, into: vm.currentRun.state)
        }
        let transcript = ChatVoiceCallMetadata.transcriptEntries(forCallId: callId, in: vm.messages)
        XCTAssertEqual(transcript.map(\.id), [anchor, visibleId, ChatMessageProjector.messageId(for: shortSpoken)])
        XCTAssertFalse(slot.generatedMessageIds.contains(visibleId))
        XCTAssertTrue(vm.messages.contains {
            ChatMessageProjector.messageId(for: $0) == visibleId && ChatMessageProjector.isVisibleInTimeline($0)
        })
        let spokenStored = try XCTUnwrap(vm.messages.first { $0.id == shortSpoken.id })
        XCTAssertTrue(ChatMessageProjector.isVoiceCallTranscript(spokenStored))
        let formatted = VoiceDualTrackFormatter.format("好的，我已经把完整链接放到对话里了。", producedVisibleTimelineReply: false)
        XCTAssertEqual(formatted.spokenSummary, "好的，我已经把完整链接放到对话里了。")

        let echo = UIMessage(
            id: shortSpoken.id, role: .assistant,
            parts: [UIMessagePart.Text(text: "完整链接：https://swift.org", metadata: nil)],
            annotations: [], createdAt: shortSpoken.createdAt, finishedAt: shortSpoken.finishedAt,
            modelId: nil, usage: nil, translation: nil
        )
        vm.spliceTaskTranscript(slot.baselineMessages + [step, echo], for: slot, into: vm.currentRun.state)
        XCTAssertEqual(slot.echoedVoiceResultID, visibleId)
        XCTAssertEqual(ChatVoiceCallMetadata.transcriptEntries(forCallId: callId, in: vm.messages).map(\.id),
                       [anchor, visibleId])
        vm.spliceTaskTranscript(slot.baselineMessages + [step, finishedMsg], for: slot, into: vm.currentRun.state)
        XCTAssertNil(slot.echoedVoiceResultID)
        XCTAssertTrue(vm.messages.contains { $0.id == finishedMsg.id && ChatMessageProjector.isVisibleInTimeline($0) })
    }

    func testSpokenStylePromptInjectsRealCompanionStatusAndRelaxesSentenceClamp() async throws {
        let settings = makeIsolatedSettingsStore()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .cascaded
        settings.voiceSettings = voicePrefs
        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false
        )
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            transportFactory: { MockCascadedVoiceTransport(replyText: "好呀。") },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }

        let beforePrompt = VoiceCallPromptPolicy.spokenStylePrompt
        XCTAssertTrue(beforePrompt.contains("当前陪伴状态：未开启"))
        XCTAssertTrue(beforePrompt.contains("控制在 1–3 句短话内"))
        XCTAssertTrue(beforePrompt.contains("get_voice_companion_status"))

        let conversationId = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: conversationId))
        _ = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":true,"durationMinutes":20,"contextHint":"讲故事"}"#,
            conversationID: conversationId, expectedEpoch: epoch, session: session
        )

        let duringPrompt = VoiceCallPromptPolicy.spokenStylePrompt
        XCTAssertTrue(duringPrompt.contains("当前陪伴状态：已开启，剩余约 20 分钟"))
        XCTAssertTrue(duringPrompt.contains("讲故事"))
        XCTAssertTrue(duringPrompt.contains("不必受限于 1–3 句短话"))
        XCTAssertFalse(duringPrompt.contains("控制在 1–3 句短话内"))

        _ = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":false}"#,
            conversationID: conversationId, expectedEpoch: epoch, session: session
        )
        let afterPrompt = VoiceCallPromptPolicy.spokenStylePrompt
        XCTAssertTrue(afterPrompt.contains("当前陪伴状态：未开启"))
        XCTAssertTrue(afterPrompt.contains("控制在 1–3 句短话内"))
    }

    func testCascadedProactivePulseRecoversAfterSpeakingEchoWithoutDeadlocking() async throws {
        let model = Model(
            modelId: "gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", id: KotlinUuid.companion.random(),
            type: .chat, customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [], abilities: [.reasoning],
            tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil
        )
        let providerSetting = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(), enabled: true, name: "Fixture", models: [model],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""), builtIn: false,
            descriptionText: nil, shortDescriptionText: nil, apiKey: "synthetic-key", baseUrl: "https://example.test/v1",
            chatCompletionsPath: "/chat/completions", useResponseApi: false, authMode: .apiKey, brand: .generic
        )
        let settings = makeIsolatedSettingsStore()
        _ = settings.addProvider(providerSetting)
        settings.setCurrentChatModelId(model.id.description())
        settings.setCurrentAssistantChatModelId(model.id.description())
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .cascaded
        voicePrefs.callInterruptMode = .auto
        settings.voiceSettings = voicePrefs
        let cloudProfile = TtsEngineProfile(
            id: "companion-echo-tts", name: "Companion Echo TTS", provider: .openaiCompatible,
            baseUrl: "https://example.test/v1", apiKeyRef: nil, linkedChatProviderId: nil, groupId: nil,
            model: "gpt-4o-mini-tts", voiceId: "coral", speed: 1.0, instructions: "", streaming: true
        )
        settings.upsertTtsProfile(cloudProfile, apiKey: "sk-companion-echo", activate: true)

        let ttsRecorder = RecordingCompanionTTS()
        let audioBackend = ImmediateCompanionAudioBackend()
        let ttsPlayer = IOSTTSPlayer(cloudSynthesizer: ttsRecorder, playbackBackend: audioBackend)
        let pipeline = NoopAudioPipeline()
        let auxProvider = ScriptedCompanionAuxProvider(responses: [
            "刚才讲到古城门刚开，说书人正拍醒木，我就接着给你讲后面的转折。"
        ])
        let vm = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false,
            auxiliaryTextProvider: auxProvider
        )
        let transport = MockCascadedVoiceTransport(replyText: "好，我先开个头，从古城门说起。")
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: pipeline,
            cuePlayer: NoopCuePlayer(),
            ttsPlayer: ttsPlayer,
            transportFactory: { transport },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }

        let conversationId = vm.currentConversationId?.toHexDashString()
        let epoch = try XCTUnwrap(session.toolEpoch(for: conversationId))
        _ = await VoiceCallSession.executeSetCompanionTool(
            #"{"enabled":true,"durationMinutes":20}"#,
            conversationID: conversationId, expectedEpoch: epoch, session: session
        )

        // Simulate speaking turn where acoustic echo fires speech activity while TTS is active (no barge-in).
        session.handleCommittedUserTranscript("给我讲个故事")
        pipeline.onSpeechActivityChanged?(true)
        try await waitUntil { ttsRecorder.spokenTexts.contains { $0.contains("古城门") } && session.phase == .listening }

        // After TTS finishes and returns to .listening, proactive pulse must NOT be deadlocked by stale didBeginUserUtterance.
        session.pollProactiveVoice(now: Date().addingTimeInterval(12))
        try await waitUntil {
            auxProvider.prompts.count == 1
                && ttsRecorder.spokenTexts.contains { $0.contains("拍醒木") }
                && session.phase == .listening
        }
        XCTAssertEqual(auxProvider.maxTokensHistory, [nil])
        XCTAssertTrue(vm.messages.contains { $0.toText().contains("拍醒木") })
    }

    func testCodexRealtimeDelegationSupportsCompanionStatusQuery() async throws {
        let signaling = makeStubSignalingClient()
        let executor = MockDelegationExecutor()
        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signaling.client, peerEngine: MockPeerEngine(),
            delegationExecutor: executor, instructions: "test"
        )
        var statusQueries = 0
        transport.attach(callbacks: VoiceCallTransportCallbacks(
            onAssistantTextDelta: { _ in }, onAssistantTurnCompleted: {}, onAssistantTurnFailed: { _ in },
            onStatusChanged: { _, _ in },
            getCompanionStatus: {
                statusQueries += 1
                return VoiceCallTool.result("ok", fields: ["in_call": true, "companion_active": true, "remaining_minutes": 18])
            }
        ))
        try await transport.start()
        defer { transport.stop() }
        signaling.socket.enqueueIncoming(#"{"type":"delegation.created","item":{"id":"status-1","target":"client","type":"delegation","content":[{"type":"input_text","text":"get_voice_companion_status"}]}}"#)
        try await waitUntil { signaling.socket.sentTexts.contains { $0.contains(#"companion_active"#) } }
        XCTAssertEqual(statusQueries, 1)
        XCTAssertTrue(executor.startedItemIds.isEmpty)
        XCTAssertEqual(VoiceCompanionRequest.parseDelegationCommand("get_voice_companion_status()"), .status)
        XCTAssertEqual(VoiceCompanionRequest.parseDelegationCommand(#"{"action":"get_voice_companion_status"}"#), .status)
    }

    func testCompanionPresentationShowsCompanionLabelAndCycleIcon() {
        XCTAssertEqual(
            VoiceCallBarPresentation.statusText(phase: .listening, isMuted: false, isCompanionModeActive: false),
            "正在聆听"
        )
        XCTAssertEqual(
            VoiceCallBarPresentation.statusText(phase: .listening, isMuted: false, isCompanionModeActive: true),
            "正在陪聊"
        )
        XCTAssertEqual(
            VoiceCallBarPresentation.statusText(phase: .listening, isMuted: true, isCompanionModeActive: true),
            "已静音"
        )
        XCTAssertEqual(
            VoiceCallBarPresentation.statusText(phase: .listening, isMuted: true, isCompanionModeActive: true, verboseMute: true),
            "麦克风已静音"
        )
        XCTAssertEqual(
            VoiceCallBarPresentation.statusText(phase: .reconnecting, isMuted: false, isCompanionModeActive: true),
            "正在重连…"
        )
        XCTAssertEqual(
            VoiceCallBarPresentation.statusText(phase: .speaking, isMuted: false, isCompanionModeActive: true),
            "正在说话"
        )

        XCTAssertFalse(VoiceCallBarPresentation.showsCompanionCycleIcon(phase: .listening, isMuted: false, isCompanionModeActive: false))
        XCTAssertEqual(
            VoiceCallBarPresentation.brandSymbol(phase: .listening, isMuted: false, isCompanionModeActive: false),
            "waveform"
        )

        XCTAssertTrue(VoiceCallBarPresentation.showsCompanionCycleIcon(phase: .listening, isMuted: false, isCompanionModeActive: true))
        XCTAssertTrue(VoiceCallBarPresentation.showsCompanionCycleIcon(phase: .speaking, isMuted: false, isCompanionModeActive: true))
        XCTAssertEqual(
            VoiceCallBarPresentation.brandSymbol(phase: .listening, isMuted: false, isCompanionModeActive: true),
            VoiceCallBarPresentation.companionCycleSymbol
        )
        XCTAssertFalse(VoiceCallBarPresentation.showsCompanionCycleIcon(phase: .listening, isMuted: true, isCompanionModeActive: true))
        XCTAssertEqual(
            VoiceCallBarPresentation.brandSymbol(phase: .listening, isMuted: true, isCompanionModeActive: true),
            "mic.slash.fill"
        )
        XCTAssertFalse(VoiceCallBarPresentation.showsCompanionCycleIcon(phase: .reconnecting, isMuted: false, isCompanionModeActive: true))
    }

    func testMutedCompanionStillSpeaksAndAcceptsTypingAfterPartialCaption() async throws {
        let settings = makeIsolatedSettingsStore()
        settings.voiceSettings.callEngineMode = .codexRealtime
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = MockRealtimeVoiceTransport()
        let session = VoiceCallSession(permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(), cuePlayer: NoopCuePlayer(),
            realtimeTransportFactory: { _ in transport }, postCallDigestEnabled: false)
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }
        _ = transport.invokeSetCompanion(.init(enabled: true, durationMinutes: 30))
        transport.emitUserDelta("还没说完")
        session.toggleMute()
        transport.emitUserDelta("迟到的转写")
        session.pollProactiveVoice(now: Date().addingTimeInterval(550))
        try await waitUntil { !transport.injectedContexts.isEmpty }
        XCTAssertTrue(transport.injectedContexts.first?.text.contains("陪伴还剩") == true)
        XCTAssertTrue(session.isMuted)
        XCTAssertTrue(session.sendCallText("继续工作"))
        try await waitUntil { transport.injectedContexts.contains { $0.text.contains("继续工作") } }
    }

    func testMutingActiveRealtimeMicAllowsOrdinaryAndCompanionGoodbyes() async throws {
        for companion in [false, true] {
            let settings = makeIsolatedSettingsStore()
            var prefs = settings.voiceSettings
            prefs.callEngineMode = .codexRealtime
            settings.voiceSettings = prefs
            let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
            let transport = MockRealtimeVoiceTransport()
            let session = VoiceCallSession(permissionChecker: GrantedPermissionChecker(),
                audioPipeline: NoopAudioPipeline(), cuePlayer: NoopCuePlayer(),
                realtimeTransportFactory: { _ in transport }, postCallDigestEnabled: false)
            await session.startCall(viewModel: vm, sharedSettings: settings)
            defer { session.endCall() }
            if companion { _ = transport.invokeSetCompanion(.init(enabled: true, durationMinutes: 1)) }
            let deadline = session.companionEndDate ?? Date().addingTimeInterval(540)
            transport.emitAudioLevels(input: 0.08, output: 0)
            session.toggleMute()
            session.pollProactiveVoice(now: deadline)
            try await waitUntil { !transport.injectedContexts.isEmpty }
            XCTAssertEqual(transport.injectedContexts.count, 1)
            XCTAssertTrue(transport.injectedContexts.first?.text.contains(companion ? "说好的时间到了" : "我先挂啦") == true)
        }
    }

    func testCodexRealtimeCompanionIsModelDrivenIgnoresAmbientNoiseAndSupportsExtendExit() async throws {
        let settings = makeIsolatedSettingsStore()
        var preferences = settings.voiceSettings
        preferences.callEngineMode = .codexRealtime
        settings.voiceSettings = preferences
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let transport = MockRealtimeVoiceTransport()
        var capturedInstructions = ""
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            realtimeTransportFactory: { context in
                capturedInstructions = context.instructions
                return transport
            },
            postCallDigestEnabled: false
        )
        await session.startCall(viewModel: vm, sharedSettings: settings)
        defer { session.endCall() }

        XCTAssertTrue(capturedInstructions.contains("主动陪伴开关"))
        XCTAssertTrue(capturedInstructions.contains("set_voice_companion_mode"))
        XCTAssertTrue(capturedInstructions.contains("普通通话时"))
        XCTAssertTrue(capturedInstructions.contains("以最新工具返回为准"))
        XCTAssertFalse(capturedInstructions.contains("必须调用"))
        XCTAssertFalse(capturedInstructions.contains("3–5 句"))

        // Ordinary user speech alone does NOT secretly activate companion mode.
        transport.emitUserTurn("陪我聊 20 分钟")
        XCTAssertFalse(session.isCompanionModeActive)
        XCTAssertNil(session.companionEndDate)
        transport.emitAssistantTurn("好呀，你想聊点什么？")
        session.pollProactiveVoice(now: Date().addingTimeInterval(15))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(transport.injectedContexts.isEmpty)

        // Model autonomously calls set_voice_companion_mode to activate companion mode.
        let toolReply = transport.invokeSetCompanion(.init(enabled: true, durationMinutes: 20, contextHint: "外面很冷"))
        XCTAssertTrue(toolReply?.contains("20 分钟") == true)
        XCTAssertTrue(session.isCompanionModeActive)
        let endAfterStart = try XCTUnwrap(session.companionEndDate)
        XCTAssertGreaterThan(endAfterStart.timeIntervalSinceNow, 19 * 60)
        XCTAssertLessThanOrEqual(endAfterStart.timeIntervalSinceNow, 21 * 60)

        transport.emitAssistantTurn("好的，我陪你聊二十分钟。")
        XCTAssertEqual(session.phase, .listening)

        // Low-level outdoor ambient wind (0.06) and whitespace-only transcript deltas must NOT block proactive companion speech.
        transport.emitAudioLevels(input: 0.06, output: 0)
        transport.emitUserDelta("   ")
        transport.emitUserTurn("   ")
        XCTAssertEqual(session.phase, .listening)

        session.pollProactiveVoice(now: Date().addingTimeInterval(11))
        try await waitUntil { transport.injectedContexts.count == 1 }
        XCTAssertTrue(transport.injectedContexts[0].text.contains("陪伴还剩约"))

        // Model autonomously extends companion mode by 15 minutes.
        transport.emitAssistantTurn("好。")
        transport.emitUserTurn("再陪我一会吧")
        let extendReply = transport.invokeSetCompanion(.init(enabled: true, durationMinutes: 15))
        XCTAssertTrue(extendReply?.contains("陪伴已开启") == true)
        XCTAssertEqual(try XCTUnwrap(session.companionEndDate).timeIntervalSince(endAfterStart), 900, accuracy: 2)

        // Saying exit-like words without a tool call must NOT override model autonomy behind its back.
        transport.emitAssistantTurn("好，再陪你十五分钟。")
        transport.emitUserTurn("退出陪伴模式")
        XCTAssertTrue(session.isCompanionModeActive)
        XCTAssertNotNil(session.companionEndDate)

        // Model autonomously calls set_voice_companion_mode(enabled: false) to exit without hanging up.
        let exitReply = transport.invokeSetCompanion(.init(enabled: false))
        XCTAssertTrue(exitReply?.contains("已退出陪伴") == true)
        XCTAssertFalse(session.isCompanionModeActive)
        XCTAssertNil(session.companionEndDate)
        XCTAssertTrue(session.isActive)
        transport.emitAssistantTurn("好的，那我先安静听你说。")
        // The model may switch off companion mode while a silence pulse is queued on MainActor.
        _ = transport.invokeSetCompanion(.init(enabled: true))
        session.pollProactiveVoice(now: Date().addingTimeInterval(15))
        _ = transport.invokeSetCompanion(.init(enabled: false))
        session.pollProactiveVoice(now: Date().addingTimeInterval(15))
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(transport.injectedContexts.count, 1)
    }

    func testRealtimeTransportUsesDualTrackAndThreeStateRoutingAndPreservesDelegationOnReconnect() async throws {
        let signalingClient = makeStubSignalingClient()
        let peer = MockPeerEngine()
        let executor = MockDelegationExecutor()
        var now = Date(timeIntervalSince1970: 1_700_000_000)

        let transport = CodexRealtimeVoiceTransport(
            signalingClient: signalingClient.client,
            peerEngine: peer,
            delegationExecutor: executor,
            instructions: "test",
            milestoneMinIntervalSeconds: 6.0,
            milestoneClock: { now }
        )

        try await transport.start()

        // 1. Trigger a long-running delegation.
        signalingClient.socket.enqueueIncoming("""
        {"type":"delegation.created","item":{"id":"del-1","type":"delegation","target":"client","content":[{"type":"input_text","text":"帮我查上海到北京的航班"}]}}
        """)
        try await waitUntil { executor.startedItemIds == ["del-1"] }

        // 2. Emit milestones: instant milestones (< 6s) suppressed, >= 6s passes, 2s later throttled, +5s passes.
        executor.emitStatus("正在思考…")
        executor.emitStatus("正在启动查询…")
        now = now.addingTimeInterval(6.5)
        executor.emitStatus("正在查询航班接口…")
        try await waitUntil {
            signalingClient.socket.sentTexts.contains { $0.contains("正在查询航班接口") }
        }
        now = now.addingTimeInterval(2.0)
        executor.emitStatus("正在筛选直飞航班…")
        now = now.addingTimeInterval(5.0)
        executor.emitStatus("已找到 6 个直飞航班，正在比价…")
        try await waitUntil {
            signalingClient.socket.sentTexts.contains { $0.contains("已找到 6 个直飞航班") }
        }
        XCTAssertFalse(signalingClient.socket.sentTexts.contains { $0.contains("正在筛选直飞航班") })

        // 3. Casual side-chat delegation arrives while del-1 is running -> MUST NOT cancel del-1.
        signalingClient.socket.enqueueIncoming("""
        {"type":"delegation.created","item":{"id":"del-chat","type":"delegation","target":"client","content":[{"type":"input_text","text":"哈哈今天天气真不错"}]}}
        """)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(executor.cancelledCount, 0)
        XCTAssertTrue(transport.hasActiveDelegation)

        XCTAssertFalse(signalingClient.socket.sentTexts.contains { $0.contains("后台任务仍在继续") })

        // 4. Steer arrives while del-1 is running -> steers in place without cancelling del-1.
        signalingClient.socket.enqueueIncoming("""
        {"type":"delegation.created","item":{"id":"del-steer","type":"delegation","target":"client","content":[{"type":"input_text","text":"对了，只看上午出发的航班"}]}}
        """)
        try await waitUntil { executor.steeredInstructions == ["对了，只看上午出发的航班"] }
        XCTAssertEqual(executor.cancelledCount, 0)

        executor.allowsSteering = false
        signalingClient.socket.enqueueIncoming("""
        {"type":"delegation.created","item":{"id":"del-no-steer","target":"client","text":"补充一下，只看直飞"}}
        """)
        try await waitUntil { signalingClient.socket.sentTexts.contains { $0.contains("这次调整没传过去") } }
        XCTAssertEqual(executor.startedItemIds, ["del-1"])

        // 5. Complete del-1 with rich Markdown + code + URL -> outbound payload is dual-track formatted.
        executor.finish(with: .init(
            text: "## 航班方案\n推荐上午 9 点虹桥直飞首都机场。\n```json\n{\"flight\":\"MU5103\"}\n```\n详情 https://example.com/flight",
            producedVisibleTimelineReply: true
        ))
        try await waitUntil {
            !transport.hasActiveDelegation && signalingClient.socket.sentTexts.contains { $0.contains("虹桥直飞首都机场") }
        }
        let sentFinal = signalingClient.socket.sentTexts.last { $0.contains("虹桥直飞首都机场") } ?? ""
        XCTAssertFalse(sentFinal.contains("https://example.com/flight"))
        XCTAssertFalse(sentFinal.contains("MU5103"))
        XCTAssertTrue(sentFinal.contains("对话里"))

        // A result arriving during reconnect belongs to the same task but a new wire session.
        signalingClient.socket.enqueueIncoming("""
        {"type":"delegation.created","item":{"id":"del-2","type":"delegation","target":"client","content":[{"type":"input_text","text":"帮我整理会议纪要"}]}}
        """)
        try await waitUntil { executor.startedItemIds == ["del-1", "del-2"] }
        transport.stopForReconnect()
        executor.finish(with: .init(text: "纪要最终结果", producedVisibleTimelineReply: true))
        try await transport.start()
        try await waitUntil {
            signalingClient.reconnectedSocket.sentTexts.contains { $0.contains("session.context.append") && $0.contains("纪要最终结果") }
        }
        XCTAssertEqual(executor.startedItemIds, ["del-1", "del-2"])
        transport.stop()
    }

    // MARK: - 5. Reconnect Pending State Injection

    func testReconnectInstructionsIncludePendingApprovalAndActiveDelegationWithoutRegressingPersona() {
        let pending = VoiceReconnectPendingStateSummary(
            pendingInteractionPrompt: "需要你确认删除旧日历事件。",
            activeDelegationPrompt: "帮我对比今年和去年的季度数据",
            recentTurnHighlights: ["用户说：先帮我跑一下对比"]
        )

        let instructions = CodexRealtimePromptBuilder.buildInstructions(
            agentName: "阿狐",
            soulMarkdown: "你是毒舌但贴心的私人助手。",
            userAddressing: "老板",
            memoryContext: "- 用户偏好简洁结论",
            isReconnectContinuation: true,
            reconnectPendingState: pending
        )

        XCTAssertTrue(instructions.contains("阿狐"))
        XCTAssertTrue(instructions.contains("老板"))
        XCTAssertTrue(instructions.contains("用户偏好简洁结论"))
        XCTAssertTrue(instructions.contains("通话重连续聊提示"))
        XCTAssertTrue(instructions.contains("后台仍在执行的任务：帮我对比今年和去年的季度数据"))
        XCTAssertTrue(instructions.contains("当前正等待用户口头确认/回答：需要你确认删除旧日历事件"))
    }

    // MARK: - 6. Cross-Device Host Intent Router

    func testHostIntentRouterRoutesPerDelegationAndGracefullyFallsBackWhenUnpaired() {
        let bothPaired = VoiceHostAvailability(hasMac: true, hasCloud: true)
        let localOnly = VoiceHostAvailability(hasMac: false, hasCloud: false)

        // Default follows current call target.
        let defaultDecision = VoiceHostIntentRouter.resolve(
            utterance: "帮我查一下今天的日程",
            defaultTarget: .local,
            defaultCloudMainDialogue: false,
            availability: bothPaired
        )
        XCTAssertEqual(defaultDecision.target, .local)
        XCTAssertFalse(defaultDecision.didOverride)
        XCTAssertNil(defaultDecision.unavailableNotice)

        // Explicit Mac mention overrides this delegation only when paired.
        let macDecision = VoiceHostIntentRouter.resolve(
            utterance: "让 Mac 帮我跑一下单测",
            defaultTarget: .local,
            defaultCloudMainDialogue: false,
            availability: bothPaired
        )
        XCTAssertEqual(macDecision.target, .mac)
        XCTAssertTrue(macDecision.didOverride)
        XCTAssertNil(macDecision.unavailableNotice)

        // Explicit Cloud mention overrides when paired.
        let cloudDecision = VoiceHostIntentRouter.resolve(
            utterance: "去云端帮我盯一下那个长任务",
            defaultTarget: .local,
            defaultCloudMainDialogue: false,
            availability: bothPaired
        )
        XCTAssertEqual(cloudDecision.target, .cloud)
        XCTAssertTrue(cloudDecision.didOverride)
        XCTAssertNil(cloudDecision.unavailableNotice)

        // Explicit Local override when default is Mac.
        let backLocal = VoiceHostIntentRouter.resolve(
            utterance: "在本机帮我设个明早七点闹钟",
            defaultTarget: .mac,
            defaultCloudMainDialogue: false,
            availability: bothPaired
        )
        XCTAssertEqual(backLocal.target, .local)
        XCTAssertTrue(backLocal.didOverride)

        // Unpaired Mac gracefully falls back to default with spoken notice.
        let fallbackMac = VoiceHostIntentRouter.resolve(
            utterance: "让 Mac 帮我打包",
            defaultTarget: .local,
            defaultCloudMainDialogue: false,
            availability: localOnly
        )
        XCTAssertEqual(fallbackMac.target, .local)
        XCTAssertFalse(fallbackMac.didOverride)
        XCTAssertEqual(fallbackMac.requestedTarget, .mac)
        XCTAssertNotNil(fallbackMac.unavailableNotice)
        XCTAssertTrue(fallbackMac.unavailableNotice?.contains("Mac") == true)
        let unavailableDefault = VoiceHostIntentRouter.resolve(
            utterance: "帮我打包", defaultTarget: .cloud, defaultCloudMainDialogue: true, availability: localOnly
        )
        XCTAssertEqual(unavailableDefault.target, .local)
        XCTAssertFalse(unavailableDefault.useCloudMainDialogue)
    }

    // MARK: - 7. Post-Call Digest, Todos, Memory Deduplication & Summary Card Persistence

    func testPostCallExtractorAndTodoPersistenceDeduplicateAndRespectSummaryCardMetadata() throws {
        let entries: [VoiceCallTranscriptEntry] = [
            .init(id: "1", isUser: true, text: "记住我以后喝美式都不要加糖。另外明天记得给张总发项目进度邮件。", timestampLabel: "14:01"),
            .init(id: "2", isUser: false, text: "好嘞，记下了，无糖美式，也帮你把给张总发进度邮件记成待办。", timestampLabel: "14:01"),
            .init(id: "3", isUser: true, text: "待会儿提醒我买猫粮。", timestampLabel: "14:02"),
            .init(id: "4", isUser: false, text: "没问题，待会儿提醒你买猫粮。", timestampLabel: "14:02"),
            .init(id: "5", isUser: true, text: "不用提醒我买牛奶。", timestampLabel: "14:03")
        ]

        let digest = VoiceCallPostCallExtractor.extractLocally(from: entries)
        XCTAssertEqual(digest.summaryPoints, [])
        XCTAssertTrue(digest.todos.contains { $0.title.contains("买猫粮") && $0.explicit })
        XCTAssertTrue(digest.todos.contains { $0.title.contains("张总") && !$0.explicit })
        XCTAssertFalse(digest.todos.contains { $0.title.contains("牛奶") })
        XCTAssertTrue(digest.memories.contains { $0.content.contains("美式") && $0.content.contains("加糖") })

        // Verify JSON parser handles fenced/wrapped JSON cleanly.
        let parsed = VoiceCallPostCallExtractor.parseAuxSummary("""
        ```json
        {"summary_points":["确认偏好无糖美式","安排给张总发进度邮件"],"todos":["给张总发项目进度邮件","买猫粮"],"memories":["用户喝美式不加糖"]}
        ```
        """)
        XCTAssertEqual(parsed, ["确认偏好无糖美式", "安排给张总发进度邮件"])

        // Verify PersonalTodoStore deduplication across repeated post-call writes.
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-postcall-todos-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let todoStore = PersonalTodoStore(storageFileURL: tempFile)

        let firstSaved = VoiceCallPostCallDigestCoordinator.persistTodos(
            [
                VoiceCallPostCallTodoCandidate(title: "买猫粮", explicit: true),
                VoiceCallPostCallTodoCandidate(title: "给张总发项目进度邮件", explicit: false),
            ],
            conversationId: "conv-1",
            todoStore: todoStore
        )
        XCTAssertEqual(firstSaved.count, 2)

        let secondSaved = VoiceCallPostCallDigestCoordinator.persistTodos(
            [
                VoiceCallPostCallTodoCandidate(title: "买猫粮！", explicit: true),
                VoiceCallPostCallTodoCandidate(title: "给张总发项目进度邮件", explicit: false),
            ],
            conversationId: "conv-1",
            todoStore: todoStore
        )
        XCTAssertTrue(secondSaved.isEmpty)
        XCTAssertEqual(todoStore.list().count, 2)

        // Verify extended summary card metadata round-trip & backward compatibility.
        let metadata = ChatVoiceCallMetadata.makeSummaryCardMetadata(
            callId: "call-42",
            durationSeconds: 95,
            turnCount: 2,
            previewLines: [.init(speaker: .user, text: "待会儿提醒我买猫粮")],
            summaryPoints: ["确认偏好无糖美式", "记录待办买猫粮"],
            extractedTodos: ["买猫粮"],
            extractedMemories: ["用户喝美式不加糖"]
        )
        let msg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .assistant,
            parts: [IosToolOutputJsonBridge.shared.textPart(text: "📞 语音通话 · 01:35", metadata: metadata)],
            annotations: [],
            createdAt: chatNowLocalDateTime(),
            finishedAt: chatNowLocalDateTime(),
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let card = ChatVoiceCallMetadata.summaryCard(for: msg)
        XCTAssertEqual(card?.callId, "call-42")
        XCTAssertEqual(card?.summaryPoints, ["确认偏好无糖美式", "记录待办买猫粮"])
        XCTAssertEqual(card?.extractedTodos, ["买猫粮"])
        XCTAssertEqual(card?.extractedMemories, ["用户喝美式不加糖"])
    }

    func testPostCallExtractorFiltersCasualRememberAndInterrogativesAndSplitsExplicitVsSuggested() throws {
        // ① Casual "我记得…" chat must yield 0 todos and 0 suggestions.
        let casualRemember = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(
                id: "c1",
                isUser: true,
                text: "我记得第一个应该是建隆,然后是乾德,然后是开宝,然后是太平兴国,后边我就不记得了",
                timestampLabel: "10:00"
            )
        ])
        XCTAssertTrue(casualRemember.todos.isEmpty)

        // ② Interrogatives with or without question mark must yield 0 todos/suggestions.
        let questionWithMark = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "q1", isUser: true, text: "你记得雍熙跟太平兴国之间的是什么？", timestampLabel: "10:01")
        ])
        XCTAssertTrue(questionWithMark.todos.isEmpty)

        let questionWithoutMark = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "q2", isUser: true, text: "你记得雍熙跟太平兴国之间的是什么", timestampLabel: "10:02")
        ])
        XCTAssertTrue(questionWithoutMark.todos.isEmpty)

        let triggeredQuestions = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "q3", isUser: true, text: "待会儿提醒我开会吗？明天要干什么", timestampLabel: "10:03")
        ])
        XCTAssertTrue(triggeredQuestions.todos.isEmpty)

        // ③ Explicit directive -> 1 .todo containing "给王总回电话".
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-p0a-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let explicitStore = PersonalTodoStore(storageFileURL: tempDir.appendingPathComponent("explicit.json"))
        let explicitDigest = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "e1", isUser: true, text: "明天下午三点提醒我给王总回电话", timestampLabel: "10:04")
        ])
        XCTAssertEqual(explicitDigest.todos.count, 1)
        XCTAssertTrue(explicitDigest.todos[0].explicit)
        XCTAssertTrue(explicitDigest.todos[0].title.contains("给王总回电话"))
        _ = VoiceCallPostCallDigestCoordinator.persistTodos(
            explicitDigest.todos,
            conversationId: "conv-p0a",
            todoStore: explicitStore
        )
        XCTAssertEqual(explicitStore.list().filter { $0.kind == .todo }.count, 1)
        XCTAssertEqual(explicitStore.list().filter { $0.kind == .suggested }.count, 0)
        XCTAssertTrue(explicitStore.list().first?.title.contains("给王总回电话") == true)

        // ④ Implicit phrasing -> 1 .suggested, 0 .todo.
        let implicitStore = PersonalTodoStore(storageFileURL: tempDir.appendingPathComponent("implicit.json"))
        let implicitDigest = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "i1", isUser: true, text: "下周要去京东门诊体检", timestampLabel: "10:05")
        ])
        XCTAssertEqual(implicitDigest.todos.count, 1)
        XCTAssertFalse(implicitDigest.todos[0].explicit)
        _ = VoiceCallPostCallDigestCoordinator.persistTodos(
            implicitDigest.todos,
            conversationId: "conv-p0a",
            todoStore: implicitStore
        )
        XCTAssertEqual(implicitStore.list().filter { $0.kind == .suggested }.count, 1)
        XCTAssertEqual(implicitStore.list().filter { $0.kind == .todo }.count, 0)
        XCTAssertEqual(implicitStore.list().first?.note, "来自语音通话，待你确认")

        // maxTodos cap is 2.
        let cappedDigest = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "m1", isUser: true, text: "提醒我交水电费。提醒我寄快递。提醒我预约洗牙。", timestampLabel: "10:06")
        ])
        XCTAssertEqual(cappedDigest.todos.count, 2)

        let repeatedDirective = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "repeat", isUser: true, text: "别忘了给王总回电话。提醒我交水电费。提醒我给王总回电话。", timestampLabel: "10:07")
        ])
        XCTAssertEqual(repeatedDirective.todos, [
            .init(title: "给王总回电话", explicit: true),
            .init(title: "交水电费", explicit: true),
        ])
    }

    func testPostCallDigestDeduplicatesRecentCompletedTodosAndCallsAuxSummarizerOnce() async throws {
        // ⑤ P1 (§6.2): Explicit directive re-creates a fresh .todo even when a matching item was completed 3 days ago;
        // uncompleted matching .todo still merges without duplicating.
        let nowMs: Int64 = 1_800_000_000_000
        let threeDaysAgoMs = nowMs - 3 * 86_400_000
        var clockMs = threeDaysAgoMs

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-p0a-dedup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let todoStore = PersonalTodoStore(
            storageFileURL: dir.appendingPathComponent("todos.json"),
            clock: { clockMs }
        )
        let prior = try todoStore.add(title: "给王总回电话", kind: .todo)
        _ = todoStore.setCompleted(id: prior.id, completed: true)

        clockMs = nowMs
        let digest = VoiceCallPostCallExtractor.extractLocally(from: [
            .init(id: "d1", isUser: true, text: "明天下午三点提醒我给王总回电话", timestampLabel: "10:10")
        ])
        let added = VoiceCallPostCallDigestCoordinator.persistTodos(
            digest.todos,
            conversationId: "conv-dedup",
            todoStore: todoStore,
            nowMs: nowMs
        )
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(todoStore.list().count, 2)
        XCTAssertEqual(todoStore.list().filter { !$0.isDoneBucket && $0.kind == .todo }.count, 1)

        // ⑥ auxSummarizer is still invoked exactly once during runPostCallDigest.
        let settings = makeIsolatedSettingsStore()
        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let store = IOSConversationStore(baseDirectory: dir)
        await store.bootstrap()
        viewModel.conversationStore = store
        viewModel.reloadFromStore()
        let callConversation = viewModel.currentRun.state
        let summaryInfo = try XCTUnwrap(
            viewModel.appendVoiceCallSummaryMarker(
                durationSeconds: 30,
                turnCount: 1,
                voiceCallId: "call-aux-once",
                in: callConversation
            )
        )
        _ = await summaryInfo.persistence.value

        var auxCallCount = 0
        let outcome = await VoiceCallPostCallDigestCoordinator.runPostCallDigest(
            callId: "call-aux-once",
            summaryMessageId: summaryInfo.messageId,
            entries: [
                .init(id: "a1", isUser: true, text: "明天下午三点提醒我买咖啡豆", timestampLabel: "10:11"),
                .init(id: "a2", isUser: false, text: "好的，已帮你记下。", timestampLabel: "10:11")
            ],
            conversationId: nil,
            conversation: callConversation,
            viewModel: viewModel,
            sharedSettings: settings,
            todoStore: todoStore,
            allowsGlobalMemory: false,
            auxSummarizer: { _ in
                auxCallCount += 1
                return #"{"summary_points":["确认购买咖啡豆"]}"#
            }
        )
        XCTAssertEqual(auxCallCount, 1)
        XCTAssertEqual(outcome.summaryPoints, ["确认购买咖啡豆"])
    }

    func testAuxiliaryTodosRejectClippedQuestionsAndNegationsAndDistinguishInvalidFromEmpty() {
        let entries: [VoiceCallTranscriptEntry] = [
            .init(id: "u1", isUser: true, text: "你会提醒我整理季度预算？", timestampLabel: "14:00"),
            .init(id: "u2", isUser: true, text: "不要回头提醒我处理报销单。", timestampLabel: "14:00"),
            .init(id: "u3", isUser: true, text: "提醒我更新项目排期。", timestampLabel: "14:01"),
        ]
        let quotes = ["提醒我整理季度预算", "提醒我处理报销单", "提醒我更新项目排期"]
        let candidates = quotes.map { TaskCaptureCandidate(title: $0, quote: $0, explicit: true, isAction: true) }
        XCTAssertEqual(VoiceCallPostCallExtractor.resolveAuxTodoCandidates(candidates, entries: entries),
                       [.init(title: "提醒我更新项目排期", explicit: true)])
        XCTAssertNil(VoiceCallPostCallExtractor.parseAuxResponse(#"{"overview":"已确认安排。","todos":[{}]}"#)?.todos)
        XCTAssertNil(VoiceCallPostCallExtractor.parseAuxResponse(#"{"overview":"已确认安排。","todos":[{"title":"更新项目排期","quote":"更新项目排期","explicit":1,"is_action":true}]}"#)?.todos)
        XCTAssertEqual(VoiceCallPostCallExtractor.parseAuxResponse(#"{"overview":"已确认安排。","todos":[]}"#)?.todos, [])
    }

    func testPostCallAuxTodoContractAndLocalVoiceRecallGapNote() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-p1-i6-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        // ⑦ Model claims explicit=true, but quote has no explicit directive cue -> downgraded to .suggested.
        // ⑧ Quote not present in user transcript -> dropped.
        // ⑨ Quote is a question -> dropped.
        let transcriptEntries: [VoiceCallTranscriptEntry] = [
            .init(id: "u1", isUser: true, text: "下周给王总回个电话确认方案，对了明天要不要开周会呢？", timestampLabel: "14:00"),
            .init(id: "a1", isUser: false, text: "好的。", timestampLabel: "14:00"),
        ]
        let auxCandidates: [TaskCaptureCandidate] = [
            TaskCaptureCandidate(title: "给王总回电话确认方案", quote: "下周给王总回个电话确认方案", explicit: true, isAction: true),
            TaskCaptureCandidate(title: "帮我订周五去上海的机票", quote: "周五帮我订去上海的机票", explicit: true, isAction: true),
            TaskCaptureCandidate(title: "确认明天周会安排", quote: "明天要不要开周会呢？", explicit: true, isAction: true),
        ]
        let resolved = VoiceCallPostCallExtractor.resolveAuxTodoCandidates(auxCandidates, entries: transcriptEntries)
        XCTAssertEqual(resolved, [.init(title: "给王总回电话确认方案", explicit: false)],
                       "Model must not upgrade to .todo without an explicit cue in quote")

        // E1 Voice Recall Gap ①–⑤
        let nowMs: Int64 = 1_796_436_000_000
        let settings = makeIsolatedSettingsStore()
        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let convStore = IOSConversationStore(baseDirectory: dir)
        await convStore.bootstrap()
        viewModel.conversationStore = convStore
        viewModel.reloadFromStore()
        let conversation = viewModel.currentRun.state

        let todoStore = PersonalTodoStore(storageFileURL: dir.appendingPathComponent("todos.json"), clock: { nowMs })
        let notesStore = AgentNotesStore(storageFileURL: dir.appendingPathComponent("notes.json"), clock: { nowMs })

        let songEntries: [VoiceCallTranscriptEntry] = [
            .init(id: "s1", isUser: true, text: "我记得第一个应该是建隆，然后是乾德，然后是开宝，然后是太平兴国，后边我就不记得了", timestampLabel: "10:00"),
            .init(id: "s2", isUser: false, text: "哈哈我一时也卡壳了。", timestampLabel: "10:00"),
        ]

        // ② auxSummarizer == nil -> 0 recall notes.
        let summaryNil = try XCTUnwrap(viewModel.appendVoiceCallSummaryMarker(durationSeconds: 20, turnCount: 1, voiceCallId: "call-nil", in: conversation))
        _ = await summaryNil.persistence.value
        _ = await VoiceCallPostCallDigestCoordinator.runPostCallDigest(
            callId: "call-nil",
            summaryMessageId: summaryNil.messageId,
            entries: songEntries,
            conversationId: nil,
            conversation: conversation,
            viewModel: viewModel,
            sharedSettings: settings,
            todoStore: todoStore,
            notesStore: notesStore,
            allowsGlobalMemory: false,
            nowMs: nowMs,
            auxSummarizer: nil
        )
        let failed = try XCTUnwrap(conversation.messages.last.flatMap(ChatVoiceCallMetadata.summaryCard))
        XCTAssertEqual(failed.minutes.digestStatus, .failed)
        XCTAssertEqual(failed.summaryPoints, [])
        XCTAssertTrue(notesStore.state.notes.isEmpty)

        // ③ User did NOT express a recall gap -> 0 recall notes even if aux returns recall_gap.
        let summaryNoCue = try XCTUnwrap(viewModel.appendVoiceCallSummaryMarker(durationSeconds: 20, turnCount: 1, voiceCallId: "call-nocue", in: conversation))
        _ = await summaryNoCue.persistence.value
        _ = await VoiceCallPostCallDigestCoordinator.runPostCallDigest(
            callId: "call-nocue",
            summaryMessageId: summaryNoCue.messageId,
            entries: [
                .init(id: "n1", isUser: true, text: "今天天气真不错，聊得挺开心", timestampLabel: "10:05"),
                .init(id: "n2", isUser: false, text: "是的！", timestampLabel: "10:05"),
            ],
            conversationId: nil,
            conversation: conversation,
            viewModel: viewModel,
            sharedSettings: settings,
            todoStore: todoStore,
            notesStore: notesStore,
            allowsGlobalMemory: false,
            nowMs: nowMs,
            auxSummarizer: { _ in
                #"{"summary_points":["聊了今天天气"],"todos":[],"recall_gap":{"question":"北宋年号","answer":"太平兴国之后是雍熙、端拱。","confident":true}}"#
            }
        )
        XCTAssertTrue(notesStore.state.notes.isEmpty)

        // ① & ⑤ North Song era names + confident recall_gap -> 1 note, 0 todos, 0 suggestions, aux called once.
        let summarySong1 = try XCTUnwrap(viewModel.appendVoiceCallSummaryMarker(durationSeconds: 45, turnCount: 2, voiceCallId: "call-song-1", in: conversation))
        _ = await summarySong1.persistence.value
        var auxCalls = 0
        _ = await VoiceCallPostCallDigestCoordinator.runPostCallDigest(
            callId: "call-song-1",
            summaryMessageId: summarySong1.messageId,
            entries: songEntries,
            conversationId: nil,
            conversation: conversation,
            viewModel: viewModel,
            sharedSettings: settings,
            todoStore: todoStore,
            notesStore: notesStore,
            allowsGlobalMemory: false,
            nowMs: nowMs,
            auxSummarizer: { _ in
                auxCalls += 1
                return #"{"summary_points":["聊到北宋早期年号"],"todos":[],"recall_gap":{"question":"太平兴国之后的北宋年号","answer":"太平兴国之后依次是雍熙、端拱、淳化、至道。","confident":true}}"#
            }
        )
        XCTAssertEqual(auxCalls, 1)
        XCTAssertTrue(todoStore.list().isEmpty)
        XCTAssertEqual(notesStore.state.notes.count, 1)
        let recallNote = try XCTUnwrap(notesStore.state.notes.first)
        XCTAssertEqual(recallNote.id, "voice-recall:call-song-1")
        XCTAssertEqual(recallNote.sourceKind, .botNote)
        XCTAssertTrue(recallNote.title.hasPrefix("通话里没接上的："))
        if ProactiveP1Policy.voiceRecallGapMarkUnverified {
            XCTAssertTrue(recallNote.body.contains("（通话后整理，未联网核对）"))
        }

        // ④ Second call on the same day -> 0 additional recall notes.
        let summarySong2 = try XCTUnwrap(viewModel.appendVoiceCallSummaryMarker(durationSeconds: 30, turnCount: 2, voiceCallId: "call-song-2", in: conversation))
        _ = await summarySong2.persistence.value
        _ = await VoiceCallPostCallDigestCoordinator.runPostCallDigest(
            callId: "call-song-2",
            summaryMessageId: summarySong2.messageId,
            entries: songEntries,
            conversationId: nil,
            conversation: conversation,
            viewModel: viewModel,
            sharedSettings: settings,
            todoStore: todoStore,
            notesStore: notesStore,
            allowsGlobalMemory: false,
            nowMs: nowMs + 3_600_000,
            auxSummarizer: { _ in
                #"{"summary_points":["再次聊到年号"],"todos":[],"recall_gap":{"question":"靖康之前的年号","answer":"宣和之后是靖康。","confident":true}}"#
            }
        )
        XCTAssertEqual(notesStore.state.notes.count, 1)
    }

    func testFullTranscriptDigestRemovesTruncationRunsMapReduceForExtraLongCallsAndSamplesEvenly() async throws {
        // 1. 35-turn call with 320-char utterance -> buildAuxPrompt retains turn 1, middle, turn 35 and full text (no 24-turn / 240-char truncation).
        let longBody = "开场重点讨论" + String(repeating: "详细方案细节", count: 55) + "尾部关键结论"
        var mediumEntries: [VoiceCallTranscriptEntry] = [
            .init(id: "t1", isUser: true, text: longBody, timestampLabel: "09:00"),
        ]
        for idx in 2...34 {
            mediumEntries.append(.init(
                id: "t\(idx)",
                isUser: idx % 2 == 1,
                text: "第\(idx)轮议题讨论内容，确认模块\(idx)的执行顺序。",
                timestampLabel: String(format: "09:%02d", idx)
            ))
        }
        mediumEntries.append(.init(id: "t35", isUser: false, text: "最后总结：明天上午十点评审最终上线清单。", timestampLabel: "09:35"))

        let prompt = VoiceCallPostCallExtractor.buildAuxPrompt(entries: mediumEntries, durationSeconds: 600)
        XCTAssertTrue(prompt.contains("开场重点讨论"), "Opening turn must not be dropped by suffix(24)")
        XCTAssertTrue(prompt.contains("尾部关键结论"), "Long turn >240 chars must not be clipped by prefix(240)")
        XCTAssertTrue(prompt.contains("第18轮议题讨论内容"), "Middle turn must be preserved")
        XCTAssertTrue(prompt.contains("明天上午十点评审最终上线清单"), "Closing turn must be preserved")

        XCTAssertEqual(VoiceCallPostCallExtractor.extractLocally(from: mediumEntries, durationSeconds: 600).summaryPoints, [])
        let longChunks = VoiceCallPostCallExtractor.chunkTranscriptEntries(mediumEntries)
        XCTAssertEqual(longChunks.flatMap { $0 }.map(\.text).joined(), mediumEntries.map(\.text).joined())

        // 3. Extra-long transcript (>12,000 chars) triggers Map-Reduce chunking + final merge preserving opening/middle/closing.
        var extraLongEntries: [VoiceCallTranscriptEntry] = []
        for idx in 1...45 {
            let phase = idx <= 15 ? "开场架构" : (idx <= 30 ? "中段排期" : "收尾上线")
            let body = "\(phase)第\(idx)段：" + String(repeating: "同步细节与风险确认，", count: 32)
            extraLongEntries.append(.init(id: "xl-\(idx)", isUser: idx % 2 == 1, text: body, timestampLabel: "10:00"))
        }
        XCTAssertGreaterThan(VoiceCallPostCallExtractor.totalTranscriptChars(entries: extraLongEntries), VoiceCallPostCallExtractor.singlePassMaxChars)

        var promptsSent: [String] = []
        let reduced = await VoiceCallPostCallExtractor.summarizeWithAuxModel(
            entries: extraLongEntries,
            durationSeconds: 1_200,
            auxSummarizer: { promptText in
                promptsSent.append(promptText)
                if promptText.contains("分段纪要") {
                    return #"{"summary_points":["开场：敲定架构拆分","中段：确定两周开发排期","中段：明确测试验收边界","收尾：安排周五灰度上线","收尾：准备回滚预案"]}"#
                }
                return #"{"summary_points":["提炼本段核心决定"],"todos":[]}"#
            }
        )
        XCTAssertGreaterThanOrEqual(promptsSent.count, 3, "Extra-long call should invoke Map chunks + Reduce merge")
        XCTAssertEqual(reduced?.summaryPoints.count, 5)
        XCTAssertTrue(promptsSent.last?.contains("分段纪要") == true)

        // 4. Persisted message supplement recovers earlier turns paged out of live memory window.
        let makeTranscriptMsg: (String, String) -> UIMessage = { text, callId in
            UIMessage(
                id: KotlinUuid.companion.random(),
                role: .user,
                parts: [IosToolOutputJsonBridge.shared.textPart(text: text, metadata: ChatVoiceCallMetadata.makeTranscriptMetadata(callId: callId))],
                annotations: [],
                createdAt: chatNowLocalDateTime(),
                finishedAt: chatNowLocalDateTime(),
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
        let earlyPersisted = makeTranscriptMsg("开场聊了预算分配", "call-full")
        let lateShared = makeTranscriptMsg("结尾确认了汇报时间", "call-full")
        let merged = VoiceCallPostCallDigestCoordinator.mergeTranscriptMessages(
            persisted: [earlyPersisted, lateShared],
            live: [lateShared]
        )
        let mergedEntries = ChatVoiceCallMetadata.transcriptEntries(forCallId: "call-full", in: merged)
        XCTAssertEqual(mergedEntries.map(\.text), ["开场聊了预算分配", "结尾确认了汇报时间"])
    }

    func testOversizedUnicodeTurnAndFailedMapKeepFullCallAvailableLocally() async {
        let text = "开场议题与预算" + String(repeating: "👩🏽‍💻", count: 5_000)
            + "中段转向排期" + String(repeating: "界", count: 5_000) + "最后确认明天上线"
        let entries = [VoiceCallTranscriptEntry(id: "long", isUser: true, text: text, timestampLabel: "09:00")]
        let chunks = VoiceCallPostCallExtractor.chunkTranscriptEntries(entries, maxChunkChars: 2_000)
        XCTAssertEqual(chunks.flatMap { $0 }.map(\.text).joined(), text)
        XCTAssertTrue(chunks.allSatisfy { VoiceCallPostCallExtractor.totalTranscriptChars(entries: $0) <= 2_000 })
        var calls = 0
        let reduced = await VoiceCallPostCallExtractor.summarizeWithAuxModel(
            entries: entries, singlePassMaxChars: 1_000, mapChunkTargetChars: 2_000
        ) { _ in
            calls += 1
            return calls == 2 ? nil : #"{"summary_points":["开场议题与预算"]}"#
        }
        XCTAssertNil(reduced)
        let local = VoiceCallPostCallExtractor.extractLocally(from: entries)
        XCTAssertEqual(local.summaryPoints, [])
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(chunks.first?.first?.text.hasPrefix("开场议题与预算") == true)
        XCTAssertTrue(chunks.last?.last?.text.hasSuffix("最后确认明天上线") == true)

        let secret = VoiceCallTranscriptEntry(
            id: "sensitive", isUser: true, text: "提醒我保存验证码：654321。下周评审产品方案。", timestampLabel: nil
        )
        XCTAssertFalse(VoiceCallPostCallExtractor.buildAuxPrompt(entries: [secret]).contains("654321"))
        XCTAssertTrue(VoiceCallPostCallExtractor.extractLocally(from: [secret]).todos.isEmpty)
    }

    // MARK: - 1 & 4. VoiceCallSession Integration (Verbal Approval Sync + In-Call Image Handoff)

    private func makeIsolatedSettingsStore() -> IOSSharedSettingsStore {
        let suite = "VoiceEnhancementsTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        var memory: [String: String] = [:]
        return IOSSharedSettingsStore(
            userDefaults: defaults,
            loadCredential: { memory[$0] },
            storeCredential: { k, v in memory[k] = v; return true },
            deleteCredential: { k in memory.removeValue(forKey: k); return true }
        )
    }

    func testVoiceCallSessionVerbalApprovalUsesSpeechStartCardAndRequiresSuccessfulWriteback() async throws {
        let settings = makeIsolatedSettingsStore()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        settings.voiceSettings = voicePrefs
        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)

        let mockTransport = MockRealtimeVoiceTransport()
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            realtimeTransportFactory: { _ in mockTransport },
            postCallDigestEnabled: false
        )

        await session.startCall(viewModel: viewModel, sharedSettings: settings)
        XCTAssertTrue(session.isActive)

        // Simulate a pending low-risk search approval in the live conversation state.
        viewModel.currentRun.state.pendingSearchApproval = SearchToolApprovalRequest(
            id: "search-req-1",
            toolName: "web_search",
            target: "明天上海天气",
            providerName: "Web",
            providerType: "builtin",
            reason: "查询实时天气"
        )

        session.pollPendingInteractionOnce()
        XCTAssertNotNil(session.activePendingInteraction)
        try await waitUntil {
            mockTransport.injectedContexts.contains { $0.text.contains("执行网络搜索") }
        }

        mockTransport.emitUserSpeechStart()
        viewModel.currentRun.state.pendingSearchApproval = nil
        viewModel.currentRun.state.pendingAskUser = ChatAskUserRequest(id: "ask-2", question: "何时出发", options: ["上午", "下午"])
        session.pollPendingInteractionOnce()
        mockTransport.emitUserDelta("批")
        mockTransport.emitUserTurn("批准")
        try await waitUntil { mockTransport.injectedContexts.contains { $0.text.contains("确认内容已变化") } }

        session.pollPendingInteractionOnce()
        mockTransport.emitUserSpeechStart()
        mockTransport.emitUserDelta("第")
        mockTransport.emitUserTurn("第二项")
        // A projected prompt alone does not mean there is a live run waiting for an answer.
        try await waitUntil { mockTransport.injectedContexts.contains { $0.text.contains("未能提交") } }
        XCTAssertEqual(viewModel.currentRun.state.pendingAskUser?.id, "ask-2")
        session.endCall()
    }

    func testVoiceCallSessionSubmitCallImagesKeepsCallActive() async throws {
        let settings = makeIsolatedSettingsStore()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        settings.voiceSettings = voicePrefs
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: settings.defaults),
            sharedSettings: settings,
            autoGenerateResponses: false
        )

        let mockTransport = MockRealtimeVoiceTransport()
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            realtimeTransportFactory: { _ in mockTransport },
            postCallDigestEnabled: false
        )

        await session.startCall(viewModel: viewModel, sharedSettings: settings)
        XCTAssertTrue(session.isActive)

        let fakeImage = ChatViewModel.PendingChatImage(
            dataUrl: "data:image/jpeg;base64,/9j/4AAQSkZJRg==",
            previewData: Data([0xFF, 0xD8, 0xFF])
        )
        let beforeCount = viewModel.messages.count
        session.submitCallImages([fakeImage], expectedCallId: "expired-call")
        XCTAssertEqual(viewModel.messages.count, beforeCount)
        session.submitCallImages([fakeImage], prompt: "看看这张咖啡菜单")

        // Call stays connected and image message enters the main timeline.
        XCTAssertTrue(session.isActive)
        XCTAssertGreaterThan(viewModel.messages.count, beforeCount)
        try await waitUntil {
            mockTransport.injectedContexts.contains { $0.text.contains("发送了 1 张图片") }
        }

        session.endCall()
    }

    private func makeVoiceAuxSettings() -> IOSSharedSettingsStore {
        let model = Model(
            modelId: "companion-fixture", displayName: "Companion Fixture", id: KotlinUuid.companion.random(),
            type: .chat, customHeaders: [], customBodies: [], inputModalities: [], outputModalities: [], abilities: [],
            tools: Set<BuiltInTools>(), contextWindowTokens: nil, providerOverwrite: nil
        )
        let providerSetting = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(), enabled: true, name: "Fixture", models: [model],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""), builtIn: false,
            descriptionText: nil, shortDescriptionText: nil, apiKey: "synthetic-key", baseUrl: "https://example.test/v1",
            chatCompletionsPath: "/chat/completions", useResponseApi: false, authMode: .apiKey, brand: .generic
        )
        let settings = makeIsolatedSettingsStore()
        _ = settings.addProvider(providerSetting)
        settings.setCurrentChatModelId(model.id.description())
        settings.setCurrentAssistantChatModelId(model.id.description())
        return settings
    }

    func testManualMinutesFromIdleThenFailedThenReadyKeepSameMessage() async throws {
        let settings = makeVoiceAuxSettings()
        let aux = ScriptedCompanionAuxProvider(responses: [
            "invalid", "# 讨论通话时间安排\n只确认了接通。\n- 暂无其他安排。",
            #"{"title":"讨论通话时间安排","overview":"已接通。","key_points":["暂无其他安排。"]}"#
        ])
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults),
                               sharedSettings: settings, auxiliaryTextProvider: aux)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        vm.conversationStore = store
        vm.reloadFromStore()
        _ = vm.appendRealtimeVoiceTranscriptMessage(role: .user, text: "喂", voiceCallId: "retry")
        let marker = try XCTUnwrap(vm.appendVoiceCallSummaryMarker(durationSeconds: 2, turnCount: 1,
                                                                  voiceCallId: "retry", digestAvailable: true))
        _ = await marker.persistence.value
        func card() -> VoiceCallSummaryCardModel? { vm.messages.last.flatMap(ChatVoiceCallMetadata.summaryCard) }
        XCTAssertEqual(card()?.minutes.digestStatus, .idle)
        for (index, status) in [VoiceDigestStatus.failed, .ready, .ready].enumerated() {
            vm.retryVoiceMinutes(marker.callId)
            vm.retryVoiceMinutes(marker.callId)
            try await waitUntil { aux.prompts.count == index + 1 && card()?.minutes.digestStatus == status }
            XCTAssertEqual(card()?.summaryPoints, index == 0 ? [] : ["暂无其他安排。"])
            XCTAssertEqual(vm.messages.last.map { ChatMessageProjector.messageId(for: $0) }, marker.messageId)
        }
        XCTAssertEqual(aux.prompts.count, 3)
        let before = try XCTUnwrap(card()?.minutes)
        vm.retryVoiceMinutes(marker.callId)
        try await waitUntil { aux.prompts.count == 4 && card()?.minutes.digestError != nil }
        XCTAssertEqual(card()?.minutes.digestStatus, .ready)
        XCTAssertEqual(card()?.minutes.markdown, before.markdown)
        XCTAssertEqual(card()?.summaryPoints, before.keyPoints)
    }

    func testInterruptedMinutesKeepOriginalAndReleaseAttempt() throws {
        let previous = VoiceCallMinutes(digestStatus: .ready, title: "确认下一次会议时间", overview: "定在周五。",
                                        keyPoints: ["周五开会。"], actionItems: ["发邀请"])
        let attempt = try XCTUnwrap(VoiceMinutesAttempt("interrupted"))
        XCTAssertNil(VoiceMinutesAttempt("interrupted"))
        let pending = previous.generating(attempt.id)
        let encoded = try XCTUnwrap(pending.encoded)
        XCTAssertEqual(VoiceCallMinutes.read(encoded, legacy: []), pending)
        attempt.finish()
        let restored = VoiceCallMinutes.read(encoded, legacy: [])
        XCTAssertEqual(restored.digestStatus, .ready)
        XCTAssertNil(restored.generationOwner)
        XCTAssertNotNil(restored.digestError)
        XCTAssertEqual(restored.markdown, previous.markdown)
        let fresh = VoiceCallMinutes(digestStatus: .idle).generating(attempt.id)
        XCTAssertEqual(VoiceCallMinutes.read(fresh.encoded, legacy: []).digestStatus, .failed)
        XCTAssertEqual(VoiceCallMinutes.read(fresh.encoded, legacy: ["旧要点"]).keyPoints, ["旧要点"])
        let retry = try XCTUnwrap(VoiceMinutesAttempt("interrupted"))
        defer { retry.finish() }
        XCTAssertNotEqual(retry.id, attempt.id)
        XCTAssertEqual(VoiceCallMinutes.read(encoded, legacy: []), restored)
    }

    func testVoiceMinutesEarlyExitAndEmptyTranscript() async throws {
        let empty = VoiceCallSummaryCardModel(callId: "empty", durationSeconds: 0, turnCount: 0, previewLines: [])
        XCTAssertFalse(empty.canGenerateMinutes)
        let legacy = VoiceCallSummaryCardModel(callId: "old", durationSeconds: 12, turnCount: 1, previewLines: [],
            minutes: .init(digestStatus: .ready, overview: "保留原纪要。"), extractedTodos: ["跟进"])
        XCTAssertTrue(legacy.canGenerateMinutes)
        XCTAssertEqual(legacy.displayMinutes.actionItems, ["跟进"])
        let settings = makeVoiceAuxSettings()
        let vm = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults), sharedSettings: settings)
        let owner = vm.currentRun.state
        _ = vm.appendRealtimeVoiceTranscriptMessage(role: .user, text: "讨论下周五的具体会议安排", voiceCallId: "abort")
        let attempt = try XCTUnwrap(VoiceMinutesAttempt("abort"))
        let marker = try XCTUnwrap(vm.appendVoiceCallSummaryMarker(durationSeconds: 12, turnCount: 1, voiceCallId: "abort",
            digestAvailable: true, attemptID: attempt.id))
        _ = await marker.persistence.value
        XCTAssertEqual(owner.messages.last.flatMap(ChatVoiceCallMetadata.summaryCard)?.minutes.digestStatus, .generating)
        vm.finishVoiceMinutes(attempt, in: owner)
        XCTAssertEqual(owner.messages.last.flatMap(ChatVoiceCallMetadata.summaryCard)?.minutes.digestStatus, .failed)
        let next = try XCTUnwrap(VoiceMinutesAttempt("abort"))
        next.finish()
        _ = vm.appendVoiceCallSummaryMarker(durationSeconds: 12, turnCount: 1, voiceCallId: "abort", digestEnabled: false)
        XCTAssertEqual(owner.messages.last.flatMap(ChatVoiceCallMetadata.summaryCard)?.minutes.digestStatus, .idle)
    }

    func testMarkdownMinutesProtectNumbersHeadingsAndInlineJSON() throws {
        let response = try XCTUnwrap(VoiceCallPostCallExtractor.parseAuxResponse("""
        # 通话纪要
        **气温** 降至 {低温}，请关注预警。
        ## 核心要点
        -5度
        1.5倍速
        *注意*
        1. 调整计划
        ## 待办
        - 通知同事
        **记忆**
        - 偏好午后开会
        """))
        XCTAssertNil(VoiceCallPostCallExtractor.parseAuxResponse("""
        {
          "title": "没有总览或要点"
        }
        """))
        XCTAssertNotEqual(response.minutes.title, "通话纪要")
        XCTAssertEqual(response.minutes.overview, "**气温** 降至 {低温}，请关注预警。")
        XCTAssertEqual(response.minutes.keyPoints, ["-5度", "1.5倍速", "*注意*", "调整计划"])
        XCTAssertEqual(response.minutes.actionItems, ["通知同事"])
        XCTAssertEqual(response.memories, ["偏好午后开会"])
        let sentence = "今天讨论了下个月部门例会上需要明确的各项具体安排。"
        let pure = try XCTUnwrap(VoiceCallPostCallExtractor.parseAuxResponse(sentence))
        XCTAssertEqual(pure.minutes.overview, sentence)
        XCTAssertEqual(pure.minutes.title, String(sentence.prefix(18)))
        XCTAssertEqual(VoiceCallPostCallExtractor.parseAuxResponse("**语音通话**\n核对 {} 后决定发布。")?.minutes.overview,
                       "核对 {} 后决定发布。")
        let fenced = "{\"overview\":\"忽略\"}\n```json\n{\"overview\":\"已确认时间。\"}\n```"
        XCTAssertEqual(VoiceCallPostCallExtractor.parseAuxResponse(fenced)?.minutes.overview, "已确认时间。")
    }

    func testStructuredMinutesAndMarkdownOnlyParseModelOutput() async throws {
        let result = try XCTUnwrap(VoiceCallPostCallExtractor.parseAuxResponse(
            #"前言 {"topic":"评审语音纪要上线方案","summary":"确认下周上线。","keyPoints":["结论：周五验收。","周五验收。",""],"actionItems":["准备测试"],"facts":["偏好中文","密码：654321"]} 完毕"#))
        XCTAssertEqual(result.minutes.title, "评审语音纪要上线方案")
        XCTAssertEqual(result.minutes.overview, "确认下周上线。")
        XCTAssertEqual(result.minutes.keyPoints, ["周五验收。"])
        XCTAssertEqual(result.minutes.actionItems, ["准备测试"])
        XCTAssertEqual(result.memories, ["偏好中文"])
        let long = String(repeating: "保留整句", count: 20) + "。"
        let md = try XCTUnwrap(VoiceCallPostCallExtractor.parseAuxResponse(
            "# 评审语音纪要上线方案\n确认下周上线。\n## 核心要点\n- \(long)\n## 待办与后续\n* 准备测试"))
        XCTAssertEqual(md.minutes.keyPoints, [long])
        XCTAssertEqual(md.minutes.overview, result.minutes.overview)
        XCTAssertEqual(md.minutes.actionItems, result.minutes.actionItems)
        XCTAssertTrue(md.minutes.markdown.contains(long))
        XCTAssertNil(VoiceCallPostCallExtractor.parseAuxResponse("解析失败"))
        XCTAssertNil(VoiceCallPostCallExtractor.parseAuxResponse(#"{"title":"语音通话"}"#))
        XCTAssertEqual(VoiceCallMinutes.read(nil, legacy: []).digestStatus, .idle)
        XCTAssertEqual(VoiceCallMinutes.read(nil, legacy: [long]).heading, "通话纪要")
        let short = VoiceCallTranscriptEntry(id: "1", isUser: true, text: "喂", timestampLabel: nil)
        XCTAssertEqual(VoiceCallMinutes.initial([short], available: true).digestStatus, .idle)
        let entries = [VoiceCallTranscriptEntry(id: "2", isUser: true, text: long, timestampLabel: nil)]
        XCTAssertEqual(VoiceCallMinutes.initial(entries, available: false).digestStatus, .failed)
        let timedOut = await VoiceCallPostCallExtractor.summarizeWithAuxModel(entries: entries, timeout: .milliseconds(5)) { _ in
            try? await Task.sleep(for: .seconds(5))
            return #"{"key_points":["不应显示"]}"#
        }
        XCTAssertNil(timedOut)
    }

    func testVoiceCallSessionPostCallDigestUpdatesSummaryCardAndPersistsDeduplicatedTodo() async throws {
        let settings = makeVoiceAuxSettings()
        var voicePrefs = settings.voiceSettings
        voicePrefs.callEngineMode = .codexRealtime
        settings.voiceSettings = voicePrefs
        let aux = ScriptedCompanionAuxProvider(responses: [
            #"{"title":"安排物业报修与饮品偏好","overview":"确认报修安排。","key_points":["稍后联系物业。"],"action_items":["联系物业"],"memories":[]}"#
        ])
        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: settings.defaults),
                                      sharedSettings: settings, auxiliaryTextProvider: aux)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voice-session-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = IOSConversationStore(baseDirectory: directory)
        await store.bootstrap()
        viewModel.conversationStore = store
        viewModel.reloadFromStore()
        let todoStore = PersonalTodoStore(storageFileURL: directory.appendingPathComponent("todos.json"))

        let mockTransport = MockRealtimeVoiceTransport()
        let session = VoiceCallSession(
            permissionChecker: GrantedPermissionChecker(),
            audioPipeline: NoopAudioPipeline(),
            cuePlayer: NoopCuePlayer(),
            realtimeTransportFactory: { _ in mockTransport },
            postCallTodoStore: todoStore,
            postCallDigestEnabled: true,
            allowsGlobalMemoryProvider: { _ in false }
        )

        await session.startCall(viewModel: viewModel, sharedSettings: settings)
        XCTAssertTrue(session.isActive)

        mockTransport.emitUserTurn("待会儿提醒我给物业打电话报修。请记住我喜欢无糖拿铁。")
        mockTransport.emitAssistantTurn("好的，待会儿提醒你给物业打电话报修。")

        session.elapsedSeconds = 42
        session.endCall()

        try await waitUntil(timeoutMs: 2_000) {
            guard let summaryMsg = store.currentMessages.last(where: ChatMessageProjector.isVoiceCallSummaryCard),
                  let card = ChatVoiceCallMetadata.summaryCard(for: summaryMsg) else {
                return false
            }
            return !card.summaryPoints.isEmpty && !card.extractedTodos.isEmpty
        }

        let summaryMsg = try XCTUnwrap(viewModel.messages.last(where: ChatMessageProjector.isVoiceCallSummaryCard))
        let card = try XCTUnwrap(ChatVoiceCallMetadata.summaryCard(for: summaryMsg))
        XCTAssertEqual(card.summaryPoints, ["稍后联系物业。"])
        XCTAssertEqual(card.minutes.digestStatus, .ready)
        XCTAssertEqual(card.minutes.title, "安排物业报修与饮品偏好")
        XCTAssertEqual(card.minutes.actionItems, ["联系物业"])
        XCTAssertEqual(aux.maxTokensHistory, [1600])
        XCTAssertTrue(card.extractedTodos.contains { $0.contains("物业") })
        XCTAssertTrue(card.extractedMemories.isEmpty)
        XCTAssertEqual(todoStore.list().count, 1)
    }

    // MARK: - Helpers & Mocks

    private func waitUntil(
        timeoutMs: Int = 1_500,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(condition(), "Timed out waiting for expected condition")
    }

    private func makeStubSignalingClient() -> (
        client: CodexRealtimeSignalingClient,
        socket: StubWebSocketConnection,
        reconnectedSocket: StubWebSocketConnection
    ) {
        let socket = StubWebSocketConnection()
        let reconnectedSocket = StubWebSocketConnection()
        let cred = StubCredentialProvider()
        let http = StubHTTPTransport()
        let connector = StubWebSocketConnector(sockets: [socket, reconnectedSocket])
        let client = CodexRealtimeSignalingClient(
            credentialProvider: cred,
            httpTransport: http,
            webSocketConnector: connector,
            retryDelaysMs: [10]
        )
        return (client, socket, reconnectedSocket)
    }
}

// MARK: - Local Test Doubles

private struct StubCredentialProvider: CodexRealtimeCredentialProviding {
    func resolveCredentials(forceRefresh: Bool) async throws -> CodexRealtimeCredentials {
        CodexRealtimeCredentials(accessToken: "tok-test", accountId: "acc-test", providerId: "codex-test")
    }
}

private struct StubHTTPTransport: CodexRealtimeHTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://chatgpt.com/backend-api/codex/realtime/calls")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 201,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/v1/realtime/calls/rtc_test123"]
        )!
        return (Data("v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n".utf8), response)
    }
}

private final class StubWebSocketConnection: CodexRealtimeWebSocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var incomingQueue: [String] = []
    private var waiter: CheckedContinuation<String, Error>?
    private var sent: [String] = []
    var sentTexts: [String] { lock.withLock { sent } }
    private var isClosed = false

    func enqueueIncoming(_ text: String) {
        let cont: CheckedContinuation<String, Error>? = lock.withLock {
            if let waiter {
                self.waiter = nil
                return waiter
            }
            incomingQueue.append(text)
            return nil
        }
        cont?.resume(returning: text)
    }

    func sendText(_ text: String) async throws {
        lock.withLock { sent.append(text) }
    }

    func receiveText() async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Result<String, Error>? = lock.withLock {
                if isClosed { return .failure(CancellationError()) }
                if !incomingQueue.isEmpty { return .success(incomingQueue.removeFirst()) }
                waiter = cont
                return nil
            }
            if let immediate { cont.resume(with: immediate) }
        }
    }

    func close(code: URLSessionWebSocketTask.CloseCode) {
        let cont: CheckedContinuation<String, Error>? = lock.withLock {
            isClosed = true
            let current = waiter
            waiter = nil
            return current
        }
        cont?.resume(throwing: CancellationError())
    }
}

private actor StubWebSocketConnector: CodexRealtimeWebSocketConnector {
    var sockets: [StubWebSocketConnection]
    init(sockets: [StubWebSocketConnection]) { self.sockets = sockets }
    func connect(request: URLRequest) async throws -> any CodexRealtimeWebSocketConnection {
        guard !sockets.isEmpty else { throw CancellationError() }
        return sockets.removeFirst()
    }
}

@MainActor
private final class MockPeerEngine: CodexRealtimePeerConnectionEngine {
    private(set) var volume = 1.0
    var onConnectionLost: ((String) -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onAudioInterruptionChanged: ((Bool) -> Void)?

    func connect(direct: Bool, exchangeOffer: @escaping (_ offerSDP: String) async throws -> String) async throws {
        _ = try await exchangeOffer("v=0\r\n")
    }
    func setInputMuted(_ muted: Bool) {}
    func setRemoteVolume(_ value: Double) { volume = value }
    func toggleSpeakerRoute() {}
    func currentAudioRoute() -> VoiceAudioRoute { .speaker }
    func pollAudioLevels() async -> CodexRealtimeAudioLevels { .init(inputLevel: 0, outputLevel: 0) }
    func close() {}
}

@MainActor
private final class MockDelegationExecutor: CodexRealtimeDelegationExecuting {
    var startedItemIds: [String] = []
    var steeredInstructions: [String] = []
    var cancelledCount = 0
    var allowsSteering = true

    private var statusCallback: (@MainActor (String?) -> Void)?
    private var continuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>?

    func executeDelegation(prompt: String, onStatus: @escaping @MainActor (String?) -> Void) async throws -> String {
        try await executeDelegationWithOutcome(itemId: "default", prompt: prompt, onStatus: onStatus).text
    }

    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome {
        startedItemIds.append(itemId)
        statusCallback = onStatus
        return try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
        }
    }

    func emitStatus(_ status: String?) {
        statusCallback?(status)
    }

    func finish(with outcome: CodexRealtimeDelegationOutcome) {
        let cont = continuation
        continuation = nil
        cont?.resume(returning: outcome)
    }

    func steerActiveDelegation(_ instruction: String) -> Bool {
        guard allowsSteering else { return false }
        steeredInstructions.append(instruction)
        return true
    }

    func cancelActiveDelegation() {
        if continuation != nil {
            cancelledCount += 1
        }
        let cont = continuation
        continuation = nil
        cont?.resume(throwing: CancellationError())
    }
}

@MainActor
private final class MockRealtimeVoiceTransport: VoiceCallTransport {
    let transportName = "mock-realtime"
    let handlesFullDuplexAudio = true
    var injectedContexts: [(text: String, channel: CodexRealtimeContextAppendChannel?)] = []
    private var callbacks: VoiceCallTransportCallbacks?

    func attach(callbacks: VoiceCallTransportCallbacks) { self.callbacks = callbacks }
    func start() async throws { callbacks?.onRealtimePhaseChanged?(.listening) }
    func submitUserUtterance(_ text: String) async throws {}
    func injectRealtimeContext(_ text: String, channel: CodexRealtimeContextAppendChannel?) async {
        injectedContexts.append((text, channel))
    }
    func emitUserTurn(_ text: String) {
        callbacks?.onAudioLevelsChanged?(0, 0)
        callbacks?.onUserTurnCompleted?(UUID().uuidString, text)
    }
    func emitUserSpeechStart() {
        callbacks?.onAudioLevelsChanged?(0.3, 0)
    }
    func emitAudioLevels(input: Float, output: Float) {
        callbacks?.onAudioLevelsChanged?(input, output)
    }
    func invokeSetCompanion(_ request: VoiceCompanionRequest) -> String? {
        callbacks?.setCompanion?(request)
    }
    func emitUserDelta(_ text: String) {
        callbacks?.onUserTranscriptDelta?(UUID().uuidString, text)
    }
    func emitAssistantDelta(_ text: String) {
        callbacks?.onAssistantTextDelta(text)
    }
    func emitAssistantTurn(_ text: String) {
        callbacks?.onAssistantTranscriptCompleted?(text, false)
    }
    func cancelCurrentTurn() {}
    func stop() {}
}

@MainActor
private struct GrantedPermissionChecker: VoiceCallPermissionChecking {
    func ensurePermissions(requireSpeechRecognition: Bool) async -> (granted: Bool, message: String?, needsSettings: Bool) {
        (true, nil, false)
    }
    func openAppSettings() {}
}

@MainActor
private final class NoopAudioPipeline: VoiceAudioPipelineControlling {
    var onAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInputLevelChanged: ((Float) -> Void)?
    var onSpeechActivityChanged: ((Bool) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onRouteChanged: ((VoiceAudioRoute) -> Void)?
    var onSessionInterrupted: ((Bool) -> Void)?
    var currentRoute: VoiceAudioRoute = .speaker
    var supportsAutomaticBargeIn: Bool = true
    var isMuted: Bool = false
    func start() async throws {}
    func stop() {}
    func resumeAfterInterruption() async throws {}
    func setMuted(_ muted: Bool) {}
    func setAgentSpeaking(_ speaking: Bool, allowAutoBargeIn: Bool) {}
    func toggleSpeakerOverride() {}
    func playReadyCue() {}
    func playSubtleThinkingCue() {}
}

@MainActor
private final class MockCascadedVoiceTransport: VoiceCallTransport {
    let transportName = "mock-cascaded"
    let handlesFullDuplexAudio = false
    private let replyText: String
    private var callbacks: VoiceCallTransportCallbacks?

    init(replyText: String) {
        self.replyText = replyText
    }

    func attach(callbacks: VoiceCallTransportCallbacks) { self.callbacks = callbacks }
    func submitUserUtterance(_ text: String) async throws {
        callbacks?.onAssistantTextDelta(replyText)
        callbacks?.onAssistantTurnCompleted()
    }
    func cancelCurrentTurn() {}
    func stop() {}
}

private final class ScriptedCompanionAuxProvider: IOSAgentTextProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [String]
    var beforeReply: (@Sendable () async -> Void)?
    private var recordedPrompts: [String] = []
    private var recordedMaxTokens: [Int32?] = []
    private var recordedModel: String?
    private var recordedLevel: ReasoningLevel?
    var lastModel: String? { lock.withLock { recordedModel } }
    var lastLevel: ReasoningLevel? { lock.withLock { recordedLevel } }

    init(responses: [String]) {
        self.queued = responses
    }

    var prompts: [String] {
        lock.withLock { recordedPrompts }
    }

    var maxTokensHistory: [Int32?] {
        lock.withLock { recordedMaxTokens }
    }

    func generateText(
        providerSetting: ProviderSetting,
        messages: [UIMessage],
        params: TextGenerationParams
    ) async throws -> MessageChunk {
        let reply: String = lock.withLock {
            recordedPrompts.append(messages.map { $0.toText() }.joined(separator: "\n"))
            recordedMaxTokens.append(params.maxTokens?.int32Value)
            recordedModel = params.model.modelId
            recordedLevel = params.reasoningLevel
            return queued.isEmpty ? "" : queued.removeFirst()
        }
        await beforeReply?()
        return IOSChatForegroundFixtures.chunk(with: IOSChatForegroundFixtures.assistantText(reply))
    }
}

private final class RecordingCompanionTTS: CloudTTSSynthesizing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var spokenTexts: [String] { lock.withLock { recorded } }

    func synthesize(text: String, profile: TtsEngineProfile, apiKey: String?, resolvedBaseUrl: String) async throws -> CloudTTSAudioChunk {
        lock.withLock { recorded.append(text) }
        return CloudTTSAudioChunk(data: Data("audio:\(text)".utf8), formatHint: "mp3")
    }
}

@MainActor
private final class ImmediateCompanionAudioBackend: StreamingAudioPlaybackBackend {
    var playbackRate: Float = 1
    var isPaused = false
    func pause() { isPaused = true }
    func resume() -> Bool { isPaused = false; return true }

    var onFinishedChunk: (() -> Void)?
    var onOutputLevelChanged: ((Float) -> Void)?

    func play(audioData: Data) throws {
        Task { @MainActor [weak self] in
            self?.onFinishedChunk?()
        }
    }
    func interrupt(fadeOutMs: Int) {}
    func stopImmediately() {}
}

@MainActor
private final class NoopCuePlayer: VoiceCallCuePlaying {
    func play(_ tone: VoiceCallCueTone) {}
    func stop() {}
}
