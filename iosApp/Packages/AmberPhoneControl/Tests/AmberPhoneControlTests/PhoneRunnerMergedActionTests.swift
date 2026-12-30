import Foundation
import XCTest
@testable import AmberPhoneControl

extension PhoneRunnerClientTests {
    private var mergedHeaders: [String: String] {
        ["X-IPU-Pid": "42", "X-IPU-Backend": "private-ax", "X-IPU-Truncated": "1",
         "X-IPU-Window-Size": "402x874", "X-IPU-Amber-Act": "1"]
    }

    private var capableObservation: [Fixture.Reply] {
        [Fixture.active, .json("GET", "/source", Fixture.anchoredTree, headers: mergedHeaders), Fixture.active]
    }

    func testTruncatedClickAndFreshFrameUseTwoRequestsAfterObserve() async throws {
        let postTree = try XCTUnwrap(JSONDecoder().decode(JSONValue.self, from: Data(Fixture.tree.utf8))["value"])
        let stability: JSONValue = .object(["stable": .bool(true), "blank": .bool(false), "waited_ms": .number(155),
            "frames": .number(3), "changed_px": .number(5), "capture_ms": .number(8), "budget_ms": .number(450)])
        let envelope: JSONValue = .object(["value": .object(["tree": postTree, "stability": stability])])
        var headers = mergedHeaders
        headers["X-IPU-Act-Completed"] = "1"
        let fixture = Fixture(capableObservation + [
            .json("POST", "/amber/act", String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self),
                  headers: headers), Fixture.active,
        ])
        let client = try makeClient(fixture)
        let before = try await client.observe(maxNodes: 1_000, includeScreenSize: true)
        XCTAssertEqual(before.screenBounds?.height, 874)
        XCTAssertTrue(before.truncated)
        let action = await client.act(.tap(ref: try XCTUnwrap(before.nodes[1].ref)),
                                      pageAnchorRef: try XCTUnwrap(before.nodes[2].ref))
        XCTAssertEqual(action, .completed)
        let after = try await client.observe(maxNodes: 1_000, includeScreenSize: true, settleBudgetMs: 450)
        XCTAssertEqual(after.screenBounds?.width, 402)
        XCTAssertNotEqual(before.observationID, after.observationID)
        XCTAssertEqual(after.nodes.count, 2)
        XCTAssertTrue(after.truncated)
        XCTAssertEqual(after.screenStability?.waitedMs, 155)
        XCTAssertEqual(fixture.requests.map(\.path), [
            "/wda/activeAppInfo", "/source", "/wda/activeAppInfo", "/amber/act", "/wda/activeAppInfo",
        ])
        let body = try JSONDecoder().decode(JSONValue.self, from: fixture.requests[3].body)
        XCTAssertEqual(body["pid"]?.integer, 42)
        XCTAssertEqual(body["bundleId"]?.string, "app.test")
        XCTAssertEqual(body["action"]?.string, "click")
        XCTAssertTrue(body["target"]?.string?.contains("submit-button") == true)
        XCTAssertTrue(body["anchor"]?.string?.contains("question") == true)
    }

    func testMergedActionRequiresPermitAndApprovedScreenRemainsStrict() async throws {
        let fixture = Fixture(capableObservation)
        let client = try makeClient(fixture)
        let observed = try await client.observe()
        let tap = PhoneAction.tap(ref: try XCTUnwrap(observed.nodes[1].ref))
        assertUnsent(await client.act(tap, permit: { false }), kind: .stopped)
        XCTAssertEqual(fixture.requests.count, 3)

        let strict = Fixture(capableObservation + [Fixture.active, .json("POST", "/elements", Fixture.oneElement), Fixture.active])
        let approved = try makeClient(strict)
        let truncated = try await approved.observe()
        assertUnsent(await approved.act(.tap(ref: try XCTUnwrap(truncated.nodes[1].ref)),
                                       approvedObservationID: truncated.observationID), kind: .staleObservation)
        XCTAssertFalse(strict.requests.contains { $0.path == "/amber/act" || $0.path.hasSuffix("/click") })
    }

    func testMergedActionNeverRetriesLostReceiptOrDroppedTarget() async throws {
        for dropped in [true, false] {
            let refusal = Fixture.Reply.json("POST", "/amber/act", #"{"value":{"error":"no such element"}}"#,
                                             status: 404, headers: ["X-IPU-Dropped": "1"])
            let fixture = Fixture(capableObservation + [dropped ? refusal : .failure("POST", "/amber/act", .timedOut)])
            let client = try makeClient(fixture)
            let frame = try await client.observe()
            let tap = PhoneAction.tap(ref: try XCTUnwrap(frame.nodes[1].ref))
            let action = await client.act(tap)
            if dropped {
                assertUnsent(action, kind: .runner)
            } else {
                guard case .unknown = action else { return XCTFail("Lost acknowledgement must be unknown") }
                assertUnsent(await client.act(tap), kind: .previousOutcomeUnknown)
            }
            XCTAssertEqual(fixture.requests.filter { $0.method == "POST" }.map(\.path), ["/amber/act"])
        }
    }

    func testCompletionReadBypassesHeavyLimitOnceAndPreservesTruncation() async throws {
        let active = Fixture.Reply.json("GET", "/wda/activeAppInfo", #"{"value":{"bundleId":"com.tencent.xin","pid":42}}"#)
        let observation = [active, Fixture.Reply.json("GET", "/source", Fixture.tree, headers: mergedHeaders), active]
        let fixture = Fixture(observation + observation + [active, .failure("GET", "/source", .timedOut)])
        let client = try PhoneRunnerClient(token: token, allowedBundleIDs: ["com.tencent.xin"],
            port: fixture.port, sessionConfiguration: fixture.configuration)
        _ = try await client.observe(maxNodes: 1_000)
        let after = try await client.observe(maxNodes: 1_000, includeScreenSize: true, bypassLightweightLimit: true)
        XCTAssertTrue(after.truncated)
        do {
            _ = try await client.observe(maxNodes: 1_000, bypassLightweightLimit: true)
            XCTFail("A full verification read must not silently retry at 300 nodes")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(fixture.requests.filter { $0.path == "/source" }.map(\.url.query),
                       ["format=json&max_nodes=300", "format=json&max_nodes=1000", "format=json&max_nodes=1000"])
    }

    func testDismissalOnlyRequestsHideKeysAndLostReceiptBlocksReplay() async throws {
        let fixture = Fixture(Fixture.inputObservation(optionalDismiss: true) + [
            Fixture.active, .json("POST", "/elements", Fixture.oneElement), Fixture.active,
            .json("POST", "/element/FRESH/value", #"{"value":null}"#), Fixture.active,
            .failure("POST", "/wda/keyboard/dismiss", .timedOut),
        ])
        let client = try makeClient(fixture)
        let observed = try await client.observe()
        let action = PhoneAction.type(ref: try XCTUnwrap(observed.nodes[1].ref), text: "hello")
        let result = await client.act(action, dismissKeyboardAfterTyping: true)
        XCTAssertEqual(result, .completed)
        let request = try XCTUnwrap(fixture.requests.last)
        let body = try JSONDecoder().decode(JSONValue.self, from: request.body)
        let keys = try XCTUnwrap(body["keyNames"]?.array?.compactMap(\.string))
        XCTAssertTrue(keys.contains("Hide keyboard"))
        XCTAssertTrue(Set(keys).isDisjoint(with: ["Return", "return", "Send", "Done", "Search"]))
        assertUnsent(await client.act(action), kind: .previousOutcomeUnknown)
    }

    func testOptionalDismissalIsSkippedOnLegacyRunnerAndNextActionWorks() async throws {
        let fixture = Fixture(Fixture.inputObservation() + [
            Fixture.active, .json("POST", "/elements", Fixture.oneElement), Fixture.active,
            .json("POST", "/element/FRESH/value", #"{"value":null}"#),
            Fixture.active, .json("POST", "/wda/keyboard/dismiss", #"{"value":null}"#)
        ])
        let client = try makeClient(fixture)
        let screen = try await client.observe()
        let result = await client.act(.type(ref: try XCTUnwrap(screen.nodes[1].ref), text: "hello"),
                                      dismissKeyboardAfterTyping: true)
        XCTAssertEqual(result, .completed)
        XCTAssertFalse(fixture.requests.contains { $0.path.contains("dismiss") })
        let explicit = await client.act(.dismissKeyboard)
        XCTAssertEqual(explicit, .completed)
        let body = try JSONDecoder().decode(JSONValue.self, from: XCTUnwrap(fixture.requests.last).body)
        XCTAssertEqual(body["keyNames"]?.array?.compactMap(\.string), ["Hide keyboard", "Dismiss Keyboard", "收起键盘", "隐藏键盘"])
    }

    func testVisualPreflightRejectsOutOfTreeSensitiveUIAndDecisionScreenshots() async throws {
        let secure = Fixture.tree.replacingOccurrences(of: "XCUIElementTypeButton", with: "XCUIElementTypeSecureTextField")
        for (tree, alert, cut) in [(secure,"0","0"), (Fixture.tree,"1","0"), (Fixture.tree,"0","1"), (Fixture.tree,"","0")] {
            let check = Fixture.Reply.json("GET", "/source", tree, headers: [
                "X-IPU-Pid": "42", "X-IPU-Truncated": cut, "X-IPU-Alert": alert])
            let legacy = [Fixture.active, .json("GET", "/source", Fixture.tree, headers: ["X-IPU-Pid": "42"]), Fixture.active]
            for decision in [false, true] {
                let fixture = Fixture(legacy + Fixture.screenshot + (decision ? [] : [Fixture.active, Fixture.screen]) + [check])
                let client = try makeClient(fixture)
                _ = try await client.observe()
                if decision {
                    do {
                        _ = try await client.screenshotObservation(forDecision: true)
                        XCTFail("Unverified screenshot must stay local")
                    } catch let problem as PhoneControlProblem { XCTAssertEqual(problem.kind, .unsupportedNode) }
                } else {
                    let shot = try await client.screenshotObservation()
                    assertUnsent(await client.act(.tapPoint(observationID: shot.observationID, x: 0.1, y: 0.14)), kind: .unsupportedNode)
                }
                XCTAssertTrue(fixture.requests.last?.url.query?.contains("alert_scan=1") == true)
                XCTAssertFalse(fixture.requests.contains { $0.method == "POST" })
            }
        }
    }

    func testSearchAndExplicitSubmitDoNotDismissKeyboardOnLegacyRunner() async throws {
        for (type, text) in [("SearchField", "query"), ("TextField", "query\u{E007}"), ("TextField", "query\n")] {
            let fixture = Fixture(Fixture.inputObservation(type: "XCUIElementType" + type) + [
                Fixture.active, .json("POST", "/elements", Fixture.oneElement), Fixture.active,
                .json("POST", "/element/FRESH/value", #"{"value":null}"#),
            ])
            let client = try makeClient(fixture)
            let observed = try await client.observe()
            let result = await client.act(.type(ref: try XCTUnwrap(observed.nodes[1].ref), text: text),
                                          dismissKeyboardAfterTyping: true)
            XCTAssertEqual(result, .completed)
            XCTAssertFalse(fixture.requests.contains { $0.path.contains("dismiss") })
        }
    }
}

extension PhoneRunnerClientTests {
    func testGoalReusesStableMergedFrameButResamplesBlankOrMovingUI() async throws {
        for (stable, blank) in [(true, false), (true, true), (false, false)] {
            var headers = mergedHeaders
            headers["X-IPU-Act-Completed"] = "1"
            let tree = try XCTUnwrap(JSONDecoder().decode(JSONValue.self, from: Data(Fixture.tree.utf8))["value"])
            let measurements: JSONValue = .object([
                "stable": .bool(stable), "blank": .bool(blank), "waited_ms": .number(190),
                "frames": .number(3), "changed_px": .number(0), "capture_ms": .number(8), "budget_ms": .number(450)
            ])
            let data = try JSONEncoder().encode(JSONValue.object(["value": .object(["tree": tree, "stability": measurements])]))
            var replies = capableObservation + [
                .json("POST", "/amber/act", String(decoding: data, as: UTF8.self), headers: headers), Fixture.active,
            ]
            if stable && !blank { replies.append(Fixture.active) }
            else {
                replies += [Fixture.settle(stable: true, blank: false),
                            .json("GET", "/source", Fixture.tree, headers: mergedHeaders), Fixture.active]
            }
            let fixture = Fixture(replies)
            let client = try makeClient(fixture)
            let before = try await client.observe(maxNodes: 1_000, includeScreenSize: true)
            let receipt = await client.act(.tap(ref: try XCTUnwrap(before.nodes[1].ref)))
            XCTAssertEqual(receipt, .completed)
            if stable && !blank {
                let sample = try await client.waitForStability()
                XCTAssertEqual(sample.waitedMs, 190)
            }
            let after = try await client.observe(maxNodes: 1_000, includeScreenSize: true,
                                                 settleBudgetMs: 800, adaptiveSettle: true)
            XCTAssertEqual(after.screenStability?.isSettled, true)
            XCTAssertEqual(fixture.requests.filter { $0.method == "POST" }.count, 1)
            XCTAssertEqual(fixture.requests.filter { $0.path == "/wda/settle" }.map(\.url.query),
                           stable && !blank ? [] : ["budget_ms=800&quiet_ms=90"])
        }
    }
}
