import AmberPhoneControl
import XCTest
@testable import iosApp

extension IOSPhoneGoalLoopTests {
    private func traversal() throws -> IOSPhoneGoalRequest {
        let arguments = """
        {"goal":"依次浏览，不要点击节目或播放","bundle_id":"app.test",
         "subgoals":[{"description":"上滑浏览喜剧闲谈"},
                     {"description":"返回目录","completion":{"kind":"visible","target":{"identifier":"hub"}}},
                     {"description":"进入心理疗愈","completion":{"kind":"visible","target":{"identifier":"topic"}}}],
         "forbidden_actions":["type"],"forbidden_labels":["订阅"],
         "completion":{"kind":"visible","target":{"identifier":"topic"}}}
        """
        guard case .runGoal(let request) = try IOSPhoneControlToolExecutor.request(
            name: "phone_run_goal", arguments: arguments, decisionFirst: true
        ) else { throw IOSPhoneGoalValidationError.invalid("expected a goal") }
        return request
    }

    private func comedy(_ id: String, row: String) -> PhoneObservation {
        observation(id, [node(id + "-back", id: "back", label: "返回"),
                         node(nil, id: "title", label: "喜剧闲谈"),
                         node(id + "-table", id: "list", type: "XCUIElementTypeTable", y: 80, width: 370, height: 700),
                         node(nil, id: "row", label: row, y: 200, depth: 2)])
    }

    func testTraversalRoundTripAndMalformedPlans() throws {
        let request = try traversal()
        let encoded = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(IOSPhoneGoalRequest.self, from: encoded), request)
        XCTAssertEqual(request.subgoals.count, 3)
        XCTAssertEqual(request.forbiddenActions, [.type])
        for invalid in [
            #""subgoals":[]"#, #""subgoals":[{"description":" " }]"#,
            #""subgoals":[{"description":"返回","ref":"stale"}]"#,
            #""subgoals":[{"description":"随便看看。"}]"#,
            #""subgoals":[{"description":"返回","completion":{"kind":"goal_reached"}}]"#,
            #""subgoals":[{"description":"返回"}],"actions":[{"action":"tap","target":{"label":"返回"}}]"#,
            #""forbidden_actions":["typo"]"#, #""forbidden_labels":[" "]"#, #""forbidden_labels":null"#
        ] {
            let json = #"{"goal":"Test","bundle_id":"app.test","completion":{"kind":"goal_reached"},"# + invalid + "}"
            XCTAssertThrowsError(try IOSPhoneControlToolExecutor.request(name: "phone_run_goal", arguments: json), invalid)
        }
    }

    func testTraversalRequiresSwipeBeforeReturningAndSavesTwoDecisions() async throws {
        let request = try traversal()
        let fixture = Fixture([
            comedy("first", row: "片头"), comedy("second", row: "新内容"),
            observation("directory", [node("hub", id: "hub", label: "目录"), node("target", id: "target", label: "心理疗愈")]),
            observation("therapy", [node(nil, id: "topic", label: "心理疗愈")])
        ])
        let result = await fixture.loop(decisionFirst: true).run(request)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.completedSubgoals, request.subgoals.map(\.description))
        XCTAssertNil(result.activeSubgoalIndex)
        XCTAssertEqual(fixture.actions, [.swipe(ref: "first-table", direction: .up),
                                         .tap(ref: "second-back"), .tap(ref: "target")])
        XCTAssertEqual(fixture.candidateBatches, [["s2u"]])
        XCTAssertEqual(result.metrics.localActions, 2)
        XCTAssertEqual(result.metrics.selectionCalls, 1)
    }

    func testNoEarlySuccessOrSkippedSubgoalEvenOnDoneOrForgedBack() async throws {
        let request = IOSPhoneGoalRequest(goal: "按顺序浏览", bundleID: "app.test",
            completion: .init(kind: .visible, target: .init(identifier: "title")), subgoals: try traversal().subgoals)
        for choice in [IOSJevPhoneControlService.Selection.action("n0"), .batch(.init(action: .verifyDone))] {
            let fixture = Fixture([comedy("first", row: "A")])
            fixture.selections = [choice]
            let result = await fixture.loop(decisionFirst: true).run(request)
            XCTAssertEqual(result.reasonCode, .invalidDecision)
            XCTAssertEqual(result.activeSubgoalIndex, 0)
            XCTAssertTrue(result.completedSubgoals.isEmpty)
            XCTAssertTrue(fixture.actions.isEmpty)
        }
        let unchanged = Fixture([comedy("first", row: "A"), comedy("second", row: "A")])
        let result = await unchanged.loop(decisionFirst: true).run(request)
        XCTAssertEqual(result.reasonCode, .stepExpectationUnmet)
        XCTAssertEqual(result.activeSubgoalIndex, 0)
        XCTAssertEqual(unchanged.actions, [.swipe(ref: "first-table", direction: .up)])
    }

    func testWrongBackDestinationPreservesOnlyVerifiedPrefix() async throws {
        let fixture = Fixture([comedy("a", row: "A"), comedy("b", row: "B"),
                               observation("wrong", [node("tap", id: "topic", label: "心理疗愈")])])
        let result = await fixture.loop(decisionFirst: true).run(try traversal())
        XCTAssertEqual(result.reasonCode, .stepExpectationUnmet)
        XCTAssertEqual(result.activeSubgoalIndex, 1)
        XCTAssertEqual(result.completedSubgoals, ["上滑浏览喜剧闲谈"])
        XCTAssertEqual(fixture.actions.count, 2)
    }

    func testDirectoryReturnCreditsEachNewBranchOnce() async {
        func hub(_ id: String) -> PhoneObservation {
            observation(id, [node(id + "A", id: "a", label: "喜剧闲谈"),
                             node(id + "B", id: "b", label: "心理疗愈", y: 100)])
        }
        func page(_ id: String, _ name: String) -> PhoneObservation {
            observation(id, [node(id, id: "back", label: "返回"), node(nil, id: "title", label: name)])
        }
        let request = IOSPhoneGoalRequest(goal: "浏览分类", bundleID: "app.test",
                                          completion: .init(kind: .visible, target: .init(identifier: "done")))
        let fixture = Fixture([hub("0"), page("1", "喜剧闲谈"), hub("2"), page("3", "心理疗愈"),
                               hub("4"), page("5", "喜剧闲谈"), hub("6")])
        fixture.selections = ["n0","n0","n1","n0","n0","n0"].map { .action($0) }
        let result = await fixture.loop(decisionFirst: true).run(request)
        XCTAssertEqual(fixture.actions.count, 6)
        XCTAssertEqual(result.reasonCode, .oscillation)
    }

    func testBansRemoveRankedEpisodeAndItsTitleBeforeSelectionAndRejectForgedIDs() async {
        let screen = observation("rank", [
            node("bad", id: "rank", type: "XCUIElementTypeCell", label: "最热榜，第1个，基本无害"),
            node("child", id: "title", type: "XCUIElementTypeStaticText", label: "基本无害", depth: 2),
            node("play", id: "playButton", label: "开始播放"), node("follow", id: "follow", label: "订阅"),
            node("ok", id: "entry", label: "最热榜")
        ])
        var request = IOSPhoneGoalRequest(goal: "寻找榜单入口，不要点击节目或播放", bundleID: "app.test",
                                          completion: .init(kind: .goalReached))
        request.forbiddenLabels = ["订阅"]
        let fixture = Fixture([screen])
        fixture.selections = [.action("n0")]
        let result = await fixture.loop(decisionFirst: true).run(request)
        XCTAssertEqual(fixture.candidateBatches, [["n4"]])
        XCTAssertEqual(result.reasonCode, .invalidDecision)
        XCTAssertTrue(fixture.actions.isEmpty)
        request.forbiddenActions = [.tap]
        let noTaps = Fixture([screen])
        _ = await noTaps.loop(decisionFirst: true).run(request)
        XCTAssertEqual(noTaps.candidateBatches, [[]])
        XCTAssertTrue(noTaps.actions.isEmpty)
    }

    func testForbiddenControlAlsoExcludesChildTitleAndExplicitTap() async {
        for role in ["Switch", "Toggle", "Tab", "TabBarItem", "MenuItem"] {
            let screen = observation("settings", [
                node("parent", id: "autoPlaySwitch", type: "XCUIElementType" + role, label: "自动"),
                node("child", id: "caption", type: "XCUIElementTypeStaticText", label: "连续收听", depth: 2),
                node("safe", id: "next", label: "其他", y: 100)
            ])
            var request = IOSPhoneGoalRequest(goal: "查看设置", bundleID: "app.test", completion: .init(kind: .goalReached))
            request.forbiddenLabels = ["autoPlaySwitch"]
            let forged = Fixture([screen])
            forged.selections = [.action("n1")]
            let result = await forged.loop(decisionFirst: true).run(request)
            XCTAssertEqual(forged.candidateBatches, [["n2"]], role)
            XCTAssertEqual(result.reasonCode, .invalidDecision)
            XCTAssertTrue(forged.actions.isEmpty)
            let done = IOSPhoneGoalExpectation(kind: .visible, target: .init(identifier: "done"))
            var listed = IOSPhoneGoalRequest(goal: "查看设置", bundleID: "app.test",
                actions: [.init(action: .tap, target: .init(label: "连续收听", type: "XCUIElementTypeStaticText"))],
                completion: done)
            listed.forbiddenLabels = request.forbiddenLabels
            let explicit = Fixture([screen])
            let blocked = await explicit.loop().run(listed)
            XCTAssertEqual(blocked.reasonCode, .noExecutableCandidates, role)
            XCTAssertTrue(explicit.actions.isEmpty)
        }
    }

    func testAlreadyVisibleSubgoalRequiresNewTargetEvidenceAndPreservesPrefix() async {
        let target = IOSPhoneGoalExpectation(kind: .visible, target: .init(label: "心理疗愈"))
        let request = IOSPhoneGoalRequest(goal: "进入分类", bundleID: "app.test", completion: target,
            subgoals: [.init(description: "点击「目录」。"), .init(description: "进入心理疗愈", completion: target)])
        let home = observation("home", [node("hub", id: "open", label: "目录")])
        let button = node("item", id: "topic", label: "心理疗愈")
        let hub = observation("hub", [node(nil, id: "hub", label: "目录"), button,
                                      node(nil, id: "badge", value: "1", y: 180)])
        for navigated in [false, true] {
            let title = node(nil, id: "title", type: "XCUIElementTypeStaticText", label: "心理疗愈", y: 80)
            let after = observation("after", [node(nil, id: "hub", label: "目录"), navigated ? title : button,
                                               node(nil, id: "badge", value: "2", y: 180)])
            let fixture = Fixture([home, hub, after])
            let result = await fixture.loop(decisionFirst: true).run(request)
            XCTAssertEqual(result.reasonCode, navigated ? .completed : .stepExpectationUnmet)
            XCTAssertEqual(result.completedSubgoals, navigated ? request.subgoals.map(\.description) : ["点击「目录」。"])
            XCTAssertEqual(result.activeSubgoalIndex, navigated ? nil : 1)
            XCTAssertEqual(fixture.actions, [.tap(ref: "hub"), .tap(ref: "item")])
        }
    }

    func testExplicitCompletionAllowsDescriptiveTapOnlyViaDecision() async {
        let target = IOSPhoneGoalExpectation(kind: .visible, target: .init(identifier: "results"))
        let request = IOSPhoneGoalRequest(goal: "搜索", bundleID: "app.test", completion: target,
            subgoals: [.init(description: "点击搜索按钮。", completion: target)])
        let fixture = Fixture([observation("before", [node("search", id: "search", label: "搜索")]),
                               observation("after", [node(nil, id: "results", label: "结果")])])
        let result = await fixture.loop().run(request)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(fixture.chooseCount, 1)
        XCTAssertEqual(fixture.actions, [.tap(ref: "search")])
    }

    func testBannedSequenceActionNeverExecutesLocally() async {
        let done = IOSPhoneGoalExpectation(kind: .visible, target: .init(identifier: "done"))
        var request = IOSPhoneGoalRequest(goal: "浏览目录", bundleID: "app.test", steps: [
            .init(pageAnchor: .init(identifier: "hub"), actions: [.init(action: .tap, target: .init(identifier: "player"))],
                  expectation: done)
        ], completion: done)
        request.forbiddenLabels = ["播放"]
        let fixture = Fixture([observation("hub", [node("hub", id: "hub"), node("bad", id: "player", label: "播放")])])
        let result = await fixture.loop().run(request)
        XCTAssertEqual(result.reasonCode, .noExecutableCandidates)
        XCTAssertTrue(fixture.actions.isEmpty)
        XCTAssertEqual(fixture.chooseCount, 0)
    }

    func testClippedAndOverlappingLabelsArePrunedButDistinctRowsStillRequireDecision() async {
        let screen = observation("list", [
            node("old", id: "old", label: "学习提升", y: -779),
            node("edge", id: "edge", label: "学习提升", y: -1),
            node("first", id: "a", label: "学习提升", y: 80),
            node("alias", id: "alias", label: "学习提升", y: 80),
            node("second", id: "b", label: "学习提升", y: 280)
        ])
        var request = IOSPhoneGoalRequest(goal: "打开分类", bundleID: "app.test", completion: .init(kind: .goalReached))
        request.subgoals = [.init(description: "进入学习提升")]
        let fixture = Fixture([screen])
        fixture.selections = [.handback("ambiguous")]
        _ = await fixture.loop(decisionFirst: true).run(request)
        XCTAssertEqual(fixture.candidateBatches, [["n2", "n4"]])
        XCTAssertTrue(fixture.candidateDescriptions[0][1].contains("same_name=2_of_2"))
        XCTAssertTrue(fixture.actions.isEmpty)
    }
}

extension IOSPhoneGoalLoopTests {
    func testOutboundJevStateKeepsOriginalIndicesWithoutClippedOrDuplicateRows() async throws {
        let screen = observation("list", [
            node("old", id: "old", label: "屏外单集", y: -779),
            node("alias", id: "entry", label: "学习提升", y: 80),
            node("title", id: "entry", label: "学习提升", y: 80),
            node("other", id: "entry", label: "学习提升", y: 300),
            node("edge", id: "edge", label: "顶部裁切", y: -1),
            node("below", id: "bottom", label: "屏幕下方", y: 1000)
        ])
        let transport = JevStubTransport { _ in
            (Data(#"{"model":"jev-phone-fixture-v1","answers":{"single.next_step":{"type":"choice","choice":"n3","confidence":0.98}}}"#.utf8), jevResponse(200))
        }
        let settings: IOSJevSettings = {
            var settings = IOSJevSettings()
            settings.setPinnedModelVersion("jev-phone-fixture-v1")
            settings.setMode(.active, for: .phoneActions)
            return settings
        }()
        let coordinator = IOSJevDecisionCoordinator(deps: .init(
            client: IOSJevClient(transport: transport), settingsProvider: { settings },
            apiKeyProvider: { "fixture-key" }, now: { Date() }, metricsStore: { _, _ in }
        ))
        let jev = IOSJevPhoneControlService(deps: .init(coordinator: coordinator, settingsProvider: { settings }))
        let result = await jev.chooseAction(goal: "选择第二项", observation: screen,
                                            candidates: IOSPhoneGoalLoop.liveCandidates(in: screen).map(\.decisionCandidate),
                                            recentSteps: [], runID: "pruned")
        XCTAssertEqual(result, .action("n3"))
        let body = try XCTUnwrap(transport.lastBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let state = try XCTUnwrap(json["state"] as? String)
        for label in ["屏外单集", "顶部裁切", "屏幕下方"] {
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(label))
        }
        XCTAssertTrue(state.contains("e1 Button"))
        XCTAssertTrue(state.contains("e3 Button"))
        XCTAssertFalse(state.contains("e2 Button"))
    }

    func testFifteenActionsAcrossFiveBranchesWithoutSkippingOrExtraDecisions() async {
        var frames: [PhoneObservation] = []
        let destination = IOSPhoneGoalExpectation(kind: .visible, target: .init(identifier: "hub"))
        var request = IOSPhoneGoalRequest(goal: "逐个浏览分类后返回目录", bundleID: "app.test", completion: destination)
        for index in 0...5 {
            frames.append(observation("hub\(index)", [node(nil, id: "hub", label: "目录")] +
                (0..<5).map { node("c\($0)", id: "category\($0)", label: "分类\($0)", y: Double(100 + 60 * $0)) }))
            if index == 5 { break }
            let name = "分类\(index)"
            for row in ["第一条", "第二条"] {
                frames.append(observation(name + row, [
                    node(nil, id: "title", label: name), node("back", id: "back", label: "返回", x: 140),
                    node("list", id: "table", type: "XCUIElementTypeTable", y: 100, width: 380, height: 600),
                    node(nil, id: "content", label: row, y: 140, depth: 2)
                ]))
            }
            request.subgoals += [.init(description: "进入" + name), .init(description: "上滑浏览" + name),
                                 .init(description: "返回目录", completion: destination)]
        }
        let fixture = Fixture(frames)
        let result = await fixture.loop(decisionFirst: true).run(request)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.completedSubgoals, request.subgoals.map(\.description))
        XCTAssertEqual(fixture.actions.count, 15)
        XCTAssertEqual(result.metrics.localActions, 10)
        XCTAssertEqual(fixture.chooseCount, 5)
    }
}

extension IOSPhoneGoalLoopTests {
    func testRiskOrTruncatedTreeDoesNotUseExactLabelShortcut() async {
        for (label, truncated) in [("订阅", false), ("返回", true)] {
            let request = IOSPhoneGoalRequest(goal: "浏览", bundleID: "app.test", completion: .init(kind: .goalReached),
                                              subgoals: [.init(description: "点击" + label)])
            let fixture = Fixture([observation("page", [node("button", id: "action", label: label)], truncated: truncated)])
            fixture.selections = [.handback("unsafe")]
            _ = await fixture.loop(decisionFirst: true).run(request)
            XCTAssertEqual(fixture.chooseCount, 1)
            XCTAssertTrue(fixture.actions.isEmpty)
        }
    }

    func testUnstableFrameGetsOneReadOnlyRecoveryBeforeSubgoalAcceptance() async {
        let goal = IOSPhoneGoalExpectation(kind: .visible, target: .init(identifier: "hub"))
        let request = IOSPhoneGoalRequest(goal: "返回", bundleID: "app.test", completion: goal,
                                          subgoals: [.init(description: "返回", completion: goal)])
        let before = observation("topic", [node("back", id: "back", label: "返回")])
        let settled = observation("directory", [node(nil, id: "hub", label: "目录")])
        let moving = PhoneObservation(observationID: "transition", bundleID: settled.bundleID, processID: settled.processID,
            backend: settled.backend, truncated: false, nodes: settled.nodes, screenBounds: settled.screenBounds,
            screenStability: .init(stable: false, blank: false, waitedMs: 450, frames: 8,
                                   changedPixels: 30, captureMs: 5, budgetMs: 450))
        for last in [moving, settled] {
            let fixture = Fixture([before, moving, last])
            let result = await fixture.loop(decisionFirst: true).run(request)
            XCTAssertEqual(result.reasonCode, last == moving ? .screenNotStable : .completed)
            XCTAssertEqual(result.completedSubgoals.count, last == moving ? 0 : 1)
            XCTAssertEqual(fixture.actions, [.tap(ref: "back")])
            XCTAssertEqual(fixture.observeAfterActionCount, 2)
        }
    }
}
