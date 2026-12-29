import XCTest
import UIKit
import WebKit
import Shared
@testable import iosApp

@MainActor
final class IOSWebMountSessionToolTests: IOSWebMountToolTestCase {
    func testWebMountStationsUsesRegistryAndRedactedCookieSummary() async throws {
        let controller = makeWebMountController(globalEnabled: true)
        let output = await controller.execute(toolName: "wm_stations", input: "{}", isUserInitiated: false)
        let object = try jsonObject(output)

        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["count"] as? Int, 9)
        XCTAssertFalse(output.contains("cookie-value"))
        let stations = try XCTUnwrap(object["stations"] as? [[String: Any]])
        XCTAssertEqual(object["eval_supported"] as? Bool, false)
        XCTAssertNil(object["eval_enabled"])
        XCTAssertTrue(stations.contains { ($0["id"] as? String) == "github" })
        let feishu = try XCTUnwrap(stations.first { ($0["id"] as? String) == "feishu_docs" })
        XCTAssertEqual(feishu["login_status"] as? String, "unknown")
        XCTAssertEqual(feishu["oauth_token_present"] as? Bool, false)
        let anonymous = try XCTUnwrap(stations.first { $0["auth_kind"] as? String == "anonymous" })
        XCTAssertEqual(anonymous["login_status"] as? String, "not_required")
        XCTAssertEqual(anonymous["authentication_required"] as? Bool, false)
        XCTAssertTrue(stations.allSatisfy { $0["login_verified"] as? Bool == false })
        let github = try XCTUnwrap(stations.first { $0["id"] as? String == "github" })
        XCTAssertEqual(github["login_status"] as? String, "unknown")
        XCTAssertEqual(github["authentication_evidence"] as? String, "cookie_present_unverified")
    }

    func testWebMountSiteIDAndDirectURLUseSameRegisteredHostPolicy() async throws {
        let controller = makeWebMountController(globalEnabled: true, resolveHost: { host in
            host == "github.com" ? ["198.18.0.34"] : ["10.0.0.34"]
        })
        controller.registry.setEnabled(id: "github", enabled: true)
        let site = try XCTUnwrap(controller.registry.site(id: "github"))
        for args in [["site_id": site.id], ["url": site.homepageURL]] {
            let output = try jsonObject(await controller.execute(
                toolName: "wm_open", input: IOSWebMountController.json(args),
                isUserInitiated: false, allowUnlistedHosts: true
            ))
            XCTAssertEqual(output["ok"] as? Bool, true, IOSWebMountController.json(output))
        }
        let denied = try jsonObject(await controller.execute(
            toolName: "wm_open", input: #"{"url":"https://unlisted.amber.invalid/"}"#,
            isUserInitiated: false, allowUnlistedHosts: true
        ))
        XCTAssertEqual(denied["error_code"] as? String, "dns_non_public_address")
        let runtime = try XCTUnwrap(controller.runtime as? MockWebMountRuntime)
        XCTAssertEqual(runtime.openedURLs.map(\.absoluteString), [site.homepageURL, site.homepageURL])
    }

    func testWebMountOpenAndExtractUseMockRuntimeAndRedactURLs() async throws {
        let controller = makeWebMountController(globalEnabled: true)
        controller.registry.setEnabled(id: "github", enabled: true)
        let open = await controller.execute(
            toolName: "wm_open",
            input: #"{"site_id":"github","url":"https://github.com/login?token=secret"}"#,
            isUserInitiated: false
        )
        let openObject = try jsonObject(open)
        XCTAssertEqual(openObject["ok"] as? Bool, true)
        XCTAssertFalse(open.contains("token=secret"))

        let extract = await controller.execute(toolName: "wm_extract", input: #"{"mode":"readable"}"#, isUserInitiated: false)
        XCTAssertTrue(extract.contains("Hello from mock"))
        XCTAssertFalse(extract.contains("secret"))

        let get = await controller.execute(
            toolName: "wm_get",
            input: #"{"selector":"h1","kind":"text"}"#,
            isUserInitiated: false
        )
        let getObject = try jsonObject(get)
        XCTAssertEqual(getObject["ok"] as? Bool, true)
        let result = try XCTUnwrap(getObject["result"] as? [String: Any])
        XCTAssertEqual(result["selector"] as? String, "h1")
        XCTAssertEqual(result["value"] as? String, "Hello from mock")
    }

    func testWebMountTabLifecycleAndClosedSessionFailure() async throws {
        let controller = makeWebMountController(globalEnabled: true)

        let firstList = try jsonObject(await controller.execute(toolName: "wm_tab_list", input: "{}", isUserInitiated: true))
        XCTAssertEqual(firstList["count"] as? Int, 1)

        _ = try jsonObject(await controller.execute(toolName: "wm_tab_new", input: "{}", isUserInitiated: true))
        _ = try jsonObject(await controller.execute(toolName: "wm_tab_new", input: "{}", isUserInitiated: true))
        _ = await controller.execute(toolName: "wm_tab_new", input: "{}", isUserInitiated: true)

        let list = try jsonObject(await controller.execute(toolName: "wm_tab_list", input: "{}", isUserInitiated: true))
        XCTAssertLessThanOrEqual(list["count"] as? Int ?? 0, 3)
        let listedSessions = try XCTUnwrap(list["sessions"] as? [[String: Any]])
        let listedCurrentId = try XCTUnwrap(list["current_session_id"] as? String)
        let closeTargetId = try XCTUnwrap(
            listedSessions.compactMap { $0["session_id"] as? String }.first { $0 != listedCurrentId }
        )

        let closed = try jsonObject(await controller.execute(
            toolName: "wm_tab_close",
            input: IOSWebMountController.json(["session_id": closeTargetId]),
            isUserInitiated: true
        ))
        XCTAssertEqual(closed["closed_session_id"] as? String, closeTargetId)
        let liveSessionId = try XCTUnwrap(closed["current_session_id"] as? String)

        let staleState = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": closeTargetId]),
            isUserInitiated: true
        ))
        XCTAssertEqual(staleState["ok"] as? Bool, false)
        XCTAssertTrue((staleState["error"] as? String)?.contains(closeTargetId) == true)

        let liveState = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": liveSessionId]),
            isUserInitiated: true
        ))
        XCTAssertEqual(liveState["ok"] as? Bool, true)
        XCTAssertEqual(liveState["session_id"] as? String, liveSessionId)
    }

    func testWebMountAgentSessionBindingDoesNotStealVisibleTabAndHonorsUserControl() async throws {
        let visibleRuntime = MockWebMountRuntime(sessionId: "visible-session")
        let controller = IOSWebMountController(
            registry: IOSWebMountRegistry(userDefaults: isolatedDefaults()),
            settings: IOSWebMountSettings(userDefaults: isolatedDefaults()),
            runtime: visibleRuntime,
            runtimeFactory: { MockWebMountRuntime() }
        )
        let runA = IOSWebMountExecutionContext(runId: "run-a", conversationId: "conversation-a")
        let runB = IOSWebMountExecutionContext(runId: "run-b", conversationId: "conversation-b")

        let missingBinding = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: "{}",
            isUserInitiated: false,
            context: runA
        ))
        XCTAssertEqual(missingBinding["error_code"] as? String, "session_binding_required")

        let created = try jsonObject(await controller.execute(
            toolName: "wm_tab_new",
            input: "{}",
            isUserInitiated: false,
            context: runA
        ))
        let agentSessionId = try XCTUnwrap(created["session_id"] as? String)
        XCTAssertEqual(controller.sessionStore.currentSessionId, "visible-session")

        let runAState = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: runA
        ))
        XCTAssertEqual(runAState["ok"] as? Bool, true)
        XCTAssertEqual(controller.sessionStore.currentSessionId, "visible-session")

        let missingSnapshot = try jsonObject(await controller.execute(
            toolName: "wm_scroll",
            input: IOSWebMountController.json(["session_id": agentSessionId, "by_y": 200]),
            isUserInitiated: false,
            context: runA
        ))
        XCTAssertEqual(missingSnapshot["error_code"] as? String, "snapshot_required")

        let wrongConversation = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: runB
        ))
        XCTAssertEqual(wrongConversation["error_code"] as? String, "session_binding_mismatch")

        let wrongRun = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: IOSWebMountExecutionContext(runId: "run-c", conversationId: "conversation-a")
        ))
        XCTAssertEqual(wrongRun["error_code"] as? String, "session_binding_mismatch")

        _ = try controller.sessionStore.acquireUserControl(sessionId: agentSessionId)
        let observedWhileUserControls = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: runA
        ))
        XCTAssertEqual(observedWhileUserControls["ok"] as? Bool, true)
        XCTAssertEqual(controller.sessionStore.record(sessionId: agentSessionId)?.controlOwner, .user)

        let blockedByUser = try jsonObject(await controller.execute(
            toolName: "wm_back",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: runA
        ))
        XCTAssertEqual(blockedByUser["error_code"] as? String, "user_control_active")

        _ = try controller.sessionStore.handBackToAgent(sessionId: agentSessionId)
        let resumed = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: runA
        ))
        XCTAssertEqual(resumed["ok"] as? Bool, true)

        controller.releaseAgentOwnership(runId: runA.runId)
        XCTAssertNil(controller.sessionStore.record(sessionId: agentSessionId)?.ownerRunId)
        XCTAssertEqual(
            controller.sessionStore.record(sessionId: agentSessionId)?.controlOwner,
            IOSWebMountControlOwner.none
        )

        let nextRun = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: IOSWebMountExecutionContext(runId: "run-c", conversationId: "conversation-a")
        ))
        XCTAssertEqual(nextRun["ok"] as? Bool, true)

        let otherConversation = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: runB
        ))
        XCTAssertEqual(otherConversation["error_code"] as? String, "session_binding_mismatch")

        _ = try controller.sessionStore.acquireUserControl(sessionId: agentSessionId)
        controller.releaseAgentOwnership(runId: "run-c")
        let releasedWhileUserControlled = try XCTUnwrap(
            controller.sessionStore.record(sessionId: agentSessionId)
        )
        XCTAssertNil(releasedWhileUserControlled.ownerRunId)
        XCTAssertEqual(releasedWhileUserControlled.controlOwner, .user)

        _ = try controller.sessionStore.handBackToAgent(sessionId: agentSessionId)
        XCTAssertEqual(
            controller.sessionStore.record(sessionId: agentSessionId)?.controlOwner,
            IOSWebMountControlOwner.none
        )

        let rebound = try jsonObject(await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": agentSessionId]),
            isUserInitiated: false,
            context: IOSWebMountExecutionContext(runId: "run-d", conversationId: "conversation-a")
        ))
        XCTAssertEqual(rebound["ok"] as? Bool, true)
    }

    func testWebMountAgentMutationBecomesUnknownWhenControlChangesInFlight() async throws {
        let runtime = MockWebMountRuntime(sessionId: "control-race")
        runtime.suspendsInteraction = true
        let controller = IOSWebMountController(
            registry: IOSWebMountRegistry(userDefaults: isolatedDefaults()),
            settings: IOSWebMountSettings(userDefaults: isolatedDefaults()),
            runtime: runtime,
            runtimeFactory: { MockWebMountRuntime() }
        )
        let context = IOSWebMountExecutionContext(runId: "run-race", conversationId: "conversation-race")

        let action = Task { @MainActor in
            await controller.execute(
                toolName: "wm_scroll",
                input: IOSWebMountController.json([
                    "session_id": "control-race",
                    "snapshot_id": "mock-document:0",
                    "by_y": 120
                ]),
                isUserInitiated: false,
                context: context
            )
        }
        while runtime.interactionContinuation == nil {
            await Task.yield()
        }
        _ = try controller.sessionStore.acquireUserControl(sessionId: "control-race")
        runtime.resumeInteraction()

        let result = try jsonObject(await action.value)
        XCTAssertEqual(result["status"] as? String, "unknown_after_action")
        XCTAssertEqual(result["error_code"] as? String, "unknown_after_action")
        XCTAssertEqual(result["may_have_applied"] as? Bool, true)
        XCTAssertEqual(result["verified"] as? Bool, false)
        XCTAssertEqual(controller.sessionStore.record(sessionId: "control-race")?.controlOwner, .user)
    }

    func testWebMountAgentMutationRequiresSemanticTargetAndBoundsInput() async throws {
        let controller = IOSWebMountController(
            registry: IOSWebMountRegistry(userDefaults: isolatedDefaults()),
            settings: IOSWebMountSettings(userDefaults: isolatedDefaults()),
            runtime: MockWebMountRuntime(sessionId: "visible-semantic-target"),
            runtimeFactory: { MockWebMountRuntime() }
        )
        let context = IOSWebMountExecutionContext(
            runId: "run-semantic-target",
            conversationId: "conversation-semantic-target"
        )
        let created = try jsonObject(await controller.execute(
            toolName: "wm_tab_new",
            input: "{}",
            isUserInitiated: false,
            context: context
        ))
        let sessionId = try XCTUnwrap(created["session_id"] as? String)
        let observed = try jsonObject(await controller.execute(
            toolName: "wm_observe",
            input: IOSWebMountController.json(["session_id": sessionId]),
            isUserInitiated: false,
            context: context
        ))
        let snapshotId = try XCTUnwrap(observed["snapshot_id"] as? String)
        let runtime = try XCTUnwrap(
            controller.sessionStore.runtimeIfPresent(sessionId: sessionId) as? MockWebMountRuntime
        )

        let selectorAction = try jsonObject(await controller.execute(
            toolName: "wm_click",
            input: IOSWebMountController.json([
                "session_id": sessionId,
                "snapshot_id": snapshotId,
                "selector": "#submit"
            ]),
            isUserInitiated: false,
            context: context
        ))
        XCTAssertEqual(selectorAction["error_code"] as? String, "semantic_target_required")
        XCTAssertEqual(runtime.interactionCallCount, 0)

        let oversizedKeys = try jsonObject(await controller.execute(
            toolName: "wm_keys",
            input: IOSWebMountController.json([
                "session_id": sessionId,
                "snapshot_id": snapshotId,
                "text": String(repeating: "x", count: 65)
            ]),
            isUserInitiated: false,
            context: context
        ))
        XCTAssertEqual(oversizedKeys["error_code"] as? String, "input_too_large")
        XCTAssertEqual(runtime.interactionCallCount, 0)
    }
    func testWebMountAgentNavigationBecomesUnknownWhenControlChangesInFlight() async throws {
        let runtime = MockWebMountRuntime(sessionId: "navigation-control-race")
        let controller = IOSWebMountController(
            registry: IOSWebMountRegistry(userDefaults: isolatedDefaults()),
            settings: IOSWebMountSettings(userDefaults: isolatedDefaults()),
            runtime: runtime,
            runtimeFactory: { MockWebMountRuntime() }
        )
        let context = IOSWebMountExecutionContext(
            runId: "run-navigation-race",
            conversationId: "conversation-navigation-race"
        )
        _ = await controller.execute(
            toolName: "wm_state",
            input: IOSWebMountController.json(["session_id": runtime.snapshot.sessionId]),
            isUserInitiated: false,
            context: context
        )
        runtime.suspendsBack = true

        let action = Task { @MainActor in
            await controller.execute(
                toolName: "wm_back",
                input: IOSWebMountController.json(["session_id": runtime.snapshot.sessionId]),
                isUserInitiated: false,
                context: context
            )
        }
        while runtime.navigationContinuation == nil { await Task.yield() }
        _ = try controller.sessionStore.acquireUserControl(sessionId: runtime.snapshot.sessionId)
        runtime.resumeNavigation()

        let result = try jsonObject(await action.value)
        XCTAssertEqual(result["status"] as? String, "unknown_after_action")
        XCTAssertEqual(result["error_code"] as? String, "unknown_after_action")
        XCTAssertEqual(result["may_have_applied"] as? Bool, true)
        XCTAssertEqual(controller.sessionStore.record(sessionId: runtime.snapshot.sessionId)?.controlOwner, .user)
        XCTAssertEqual(controller.sessionStore.record(sessionId: runtime.snapshot.sessionId)?.needsReopen, true)
    }

    func testWebMountPostconditionVerificationBecomesUnknownWhenControlChangesInFlight() async throws {
        let runtime = MockWebMountRuntime(sessionId: "postcondition-control-race")
        runtime.suspendsInteraction = true
        runtime.suspendedInteractionMethod = "wait"
        let controller = IOSWebMountController(
            registry: IOSWebMountRegistry(userDefaults: isolatedDefaults()),
            settings: IOSWebMountSettings(userDefaults: isolatedDefaults()),
            runtime: runtime,
            runtimeFactory: { MockWebMountRuntime() }
        )
        let context = IOSWebMountExecutionContext(
            runId: "run-postcondition-race",
            conversationId: "conversation-postcondition-race"
        )

        let action = Task { @MainActor in
            await controller.execute(
                toolName: "wm_scroll",
                input: IOSWebMountController.json([
                    "session_id": "postcondition-control-race",
                    "snapshot_id": "mock-document:0",
                    "by_y": 120,
                    "postcondition": [
                        "condition": "dom_stable",
                        "timeout_ms": 1_000
                    ]
                ]),
                isUserInitiated: false,
                context: context
            )
        }
        while runtime.interactionContinuation == nil {
            await Task.yield()
        }
        _ = try controller.sessionStore.acquireUserControl(sessionId: "postcondition-control-race")
        runtime.resumeInteraction()

        let result = try jsonObject(await action.value)
        XCTAssertEqual(result["status"] as? String, "unknown_after_action")
        XCTAssertEqual(result["error_code"] as? String, "unknown_after_action")
        XCTAssertEqual(result["may_have_applied"] as? Bool, true)
        XCTAssertEqual(result["verified"] as? Bool, false)
        XCTAssertNotNil(result["postcondition"] as? [String: Any])
        XCTAssertEqual(
            controller.sessionStore.record(sessionId: "postcondition-control-race")?.controlOwner,
            .user
        )
    }

    func testWebMountSessionTTLAndPersistentMetadataRestoreFreshRuntimeOnly() throws {
        let defaults = isolatedDefaults()
        var now: Int64 = 10_000
        var removedSessionIDs: [String] = []
        let store = IOSWebMountSessionStore(
            initialRuntime: MockWebMountRuntime(sessionId: "initial"),
            runtimeFactory: { MockWebMountRuntime() },
            restoredRuntimeFactory: { MockWebMountRuntime(sessionId: $0) },
            userDefaults: defaults,
            nowMillis: { now },
            onSessionRemoved: { removedSessionIDs.append($0) }
        )
        let initialRecordsRevision = store.recordsRevision
        let ephemeral = try store.newSession(persistent: false, makeCurrent: false)
        let persistent = try store.newSession(persistent: true, makeCurrent: false)
        XCTAssertGreaterThan(store.recordsRevision, initialRecordsRevision)
        _ = try store.bindAgentSession(
            sessionId: "initial",
            runId: "lease-run",
            conversationId: "lease-conversation",
            requiresControl: true
        )
        now += IOSWebMountSessionStore.agentLeaseMillis + 1
        let expiredLease = try XCTUnwrap(store.record(sessionId: "initial"))
        XCTAssertEqual(expiredLease.ownerRunId, "lease-run")
        XCTAssertEqual(expiredLease.controlOwner, .none)
        _ = try store.bindAgentSession(
            sessionId: "initial",
            runId: "lease-run",
            conversationId: "lease-conversation",
            requiresControl: true
        )
        XCTAssertEqual(store.record(sessionId: "initial")?.controlOwner, .agent)
        XCTAssertGreaterThan(store.record(sessionId: "initial")?.leaseExpiresAtMillis ?? 0, now)
        store.releaseAgentOwnership(runId: "lease-run")
        let beforeUserControlRevision = store.recordsRevision
        _ = try store.acquireUserControl(sessionId: "initial")
        XCTAssertGreaterThan(store.recordsRevision, beforeUserControlRevision)

        now += IOSWebMountSessionStore.ephemeralTTLMillis + 1
        XCTAssertNil(store.record(sessionId: ephemeral.id))
        XCTAssertEqual(removedSessionIDs, [ephemeral.id])
        XCTAssertNotNil(store.record(sessionId: persistent.id))
        XCTAssertEqual(store.record(sessionId: "initial")?.controlOwner, .user)

        let restoredStore = IOSWebMountSessionStore(
            runtimeFactory: { MockWebMountRuntime() },
            restoredRuntimeFactory: { MockWebMountRuntime(sessionId: $0) },
            userDefaults: defaults,
            nowMillis: { now }
        )
        let restored = try XCTUnwrap(restoredStore.record(sessionId: persistent.id))
        XCTAssertTrue(restored.persistentOptIn)
        XCTAssertTrue(restored.needsReopen)
        XCTAssertEqual(restored.status, "needs_reopen")
        XCTAssertEqual(restored.controlOwner, .none)
        let restoredRuntime = try XCTUnwrap(
            try restoredStore.runtime(sessionId: persistent.id, makeCurrent: false) as? MockWebMountRuntime
        )
        XCTAssertTrue(restoredRuntime.openedURLs.isEmpty)
        XCTAssertNil(restoredRuntime.snapshot.currentURL)
    }

    func testWebMountReclaimedAgentSessionKeepsReopenEntryAndCardState() throws {
        var now: Int64 = 30_000
        let store = IOSWebMountSessionStore(
            initialRuntime: MockWebMountRuntime(sessionId: "reopen-local"),
            runtimeFactory: { MockWebMountRuntime() },
            restoredRuntimeFactory: { MockWebMountRuntime(sessionId: $0) },
            nowMillis: { now }
        )
        let session = try store.newSession(persistent: false, makeCurrent: false)
        _ = try store.bindAgentSession(
            sessionId: session.id,
            runId: "reopen-run",
            conversationId: "reopen-conversation",
            requiresControl: true
        )
        store.hideCard(sessionId: session.id)
        store.releaseAgentOwnership(runId: "reopen-run")

        now += IOSWebMountSessionStore.ephemeralTTLMillis + 1
        let reclaimed = try XCTUnwrap(store.record(sessionId: session.id))
        XCTAssertTrue(reclaimed.needsReopen)
        XCTAssertTrue(reclaimed.cardHidden)
        XCTAssertNil(store.runtimeIfPresent(sessionId: session.id))
        XCTAssertFalse(store.activeRecords.contains { $0.id == session.id })
        store.showCard(sessionId: session.id)
        store.hideCard(sessionId: session.id)
        XCTAssertTrue(try XCTUnwrap(store.record(sessionId: session.id)).cardHidden)

        let reopened = try XCTUnwrap(store.reopen(sessionId: session.id))
        XCTAssertEqual(reopened.id, session.id)
        XCTAssertTrue(reopened.needsReopen)
        XCTAssertNotNil(store.runtimeIfPresent(sessionId: session.id))
        store.showCard(sessionId: session.id)
        XCTAssertFalse(try XCTUnwrap(store.record(sessionId: session.id)).cardHidden)
        now += IOSWebMountSessionStore.ephemeralTTLMillis + 1
        XCTAssertTrue(try XCTUnwrap(store.record(sessionId: session.id)).needsReopen)
        _ = try store.close(sessionId: session.id)
        XCTAssertNil(store.record(sessionId: session.id))
    }

    func testWebMountCardWindowKeepsFifthNextTurnAndExpiresOnSixthWhileTouchRefreshesActivity() throws {
        let dates = (0..<7).map { second in
            Kotlinx_datetimeLocalDateTime(
                year: 2026,
                month: 9,
                day: 8,
                hour: 0,
                minute: 0,
                second: Int32(second),
                nanosecond: 0
            )
        }
        let messages = dates.map { date in
            UIMessage(
                id: KotlinUuid.companion.random(),
                role: MessageRole.user,
                parts: [UIMessagePart.Text(text: "turn", metadata: nil)],
                annotations: [],
                createdAt: date,
                finishedAt: nil,
                modelId: nil,
                usage: nil,
                translation: nil
            )
        }
        let afterFifthNextTurn = ChatView.webMountRecentUserTurnStartMillis(
            from: Array(messages.prefix(6))
        )
        let afterSixthNextTurn = ChatView.webMountRecentUserTurnStartMillis(from: messages)
        XCTAssertEqual(afterFifthNextTurn, ChatContextSnapshot.epochMillis(from: dates[0]))
        XCTAssertEqual(afterSixthNextTurn, ChatContextSnapshot.epochMillis(from: dates[1]))

        var now = try XCTUnwrap(afterFifthNextTurn) + 1
        let store = IOSWebMountSessionStore(
            initialRuntime: MockWebMountRuntime(sessionId: "touch-session"),
            nowMillis: { now }
        )
        _ = try store.bindAgentSession(sessionId: "touch-session", runId: "run", conversationId: "conversation", requiresControl: true)
        store.releaseAgentOwnership(runId: "run")
        let original = try XCTUnwrap(store.record(sessionId: "touch-session"))
        XCTAssertTrue(ChatView.webMountSessionIsRetained(original, conversationId: "conversation", recentUserTurnStartMillis: afterFifthNextTurn))
        XCTAssertFalse(ChatView.webMountSessionIsRetained(original, conversationId: "conversation", recentUserTurnStartMillis: afterSixthNextTurn))

        now = try XCTUnwrap(afterSixthNextTurn) + 1
        store.touch(sessionId: original.id, makeCurrent: false)
        let renewed = try XCTUnwrap(store.record(sessionId: original.id))
        XCTAssertTrue(ChatView.webMountSessionIsRetained(renewed, conversationId: "conversation", recentUserTurnStartMillis: afterSixthNextTurn))
        XCTAssertFalse(ChatView.webMountSessionIsRetained(renewed, conversationId: "another-conversation", recentUserTurnStartMillis: afterSixthNextTurn))
        store.hideCard(sessionId: original.id)
        store.touch(sessionId: original.id, makeCurrent: false)
        XCTAssertFalse(ChatView.webMountSessionIsRetained(try XCTUnwrap(store.record(sessionId: original.id)), conversationId: "conversation", recentUserTurnStartMillis: afterSixthNextTurn))

    }

    func testWebMountWatchRouteRequiresExactLocalRegisteredSession() throws {
        let defaults = isolatedDefaults()
        let registry = IOSWebMountRegistry(userDefaults: defaults)
        let site = try XCTUnwrap(registry.sites.first)
        let store = IOSWebMountSessionStore(
            initialRuntime: MockWebMountRuntime(sessionId: "local-watch"),
            runtimeFactory: { MockWebMountRuntime() },
            userDefaults: defaults
        )
        store.tag(sessionId: "local-watch", site: site)

        let localRecord = try XCTUnwrap(store.record(sessionId: "local-watch"))
        let route = try XCTUnwrap(WebMountSiteRoute(watching: localRecord, registry: registry))
        XCTAssertEqual(route.sessionId, "local-watch")
        XCTAssertEqual(route.siteId, site.id)
        XCTAssertEqual(route.mode, .watch)

        let untagged = try store.newSession(persistent: false, makeCurrent: false)
        XCTAssertNil(WebMountSiteRoute(watching: untagged, registry: registry))

        let remote = try store.newSession(
            site: site,
            persistent: false,
            makeCurrent: false,
            backend: .moli,
            runtime: MockWebMountRuntime(sessionId: "remote-watch")
        )
        XCTAssertNil(WebMountSiteRoute(watching: remote, registry: registry))
    }

    func testWebMountSessionStoreDecodesLegacyV1MetadataWithDefaults() throws {
        let defaults = isolatedDefaults()
        let now: Int64 = 20_000
        let legacyPayload: [String: Any] = [
            "id": "legacy-local",
            "metadata": [
                "siteId": "github",
                "siteName": "GitHub",
                "lastTitle": "GitHub",
                "redactedURL": "https://github.com",
                "lastActivityMillis": now
            ]
        ]
        defaults.set(
            try JSONSerialization.data(withJSONObject: [legacyPayload]),
            forKey: "app.amber.ios.webmount.persistent-sessions.v1"
        )
        defaults.set("legacy-local", forKey: "app.amber.ios.webmount.persistent-current-session.v1")

        let store = IOSWebMountSessionStore(
            runtimeFactory: { MockWebMountRuntime() },
            restoredRuntimeFactory: { MockWebMountRuntime(sessionId: $0) },
            userDefaults: defaults,
            nowMillis: { now }
        )

        let restored = try XCTUnwrap(store.record(sessionId: "legacy-local"))
        XCTAssertEqual(restored.backend, .local)
        XCTAssertTrue(restored.persistentOptIn)
        XCTAssertTrue(restored.needsReopen)
        XCTAssertEqual(restored.controlOwner, .none)
        XCTAssertNil(restored.ownerRunId)
        XCTAssertEqual(store.currentSessionId, "legacy-local")
    }

    func testWebMountOpenTimeoutReportsOutcomeUnknown() async throws {
        let defaults = isolatedDefaults()
        let runtime = MockWebMountRuntime(sessionId: "timeout-session")
        runtime.openResultOverride = IOSWebMountRuntimeSnapshot(
            sessionId: "timeout-session",
            status: .failed,
            requestedURL: "https://github.com",
            currentURL: nil,
            title: nil,
            estimatedProgress: 0.4,
            canGoBack: false,
            canGoForward: false,
            error: "load timed out after 1000ms",
            updatedAtMillis: 123
        )
        let registry = IOSWebMountRegistry(userDefaults: defaults)
        registry.setEnabled(id: "github", enabled: true)
        let settings = IOSWebMountSettings(userDefaults: defaults)
        settings.globalEnabled = true
        let controller = IOSWebMountController(
            registry: registry,
            settings: settings,
            runtime: runtime,
            runtimeFactory: { MockWebMountRuntime() }
        )

        let result = try jsonObject(await controller.execute(
            toolName: "wm_open",
            input: #"{"site_id":"github","timeout_ms":1000}"#,
            isUserInitiated: true
        ))

        XCTAssertEqual(result["ok"] as? Bool, false)
        XCTAssertEqual(result["status"] as? String, "unknown_after_action")
        XCTAssertEqual(result["error_code"] as? String, "unknown_after_action")
        XCTAssertEqual(result["may_have_applied"] as? Bool, true)
        XCTAssertEqual(controller.sessionStore.record(sessionId: "timeout-session")?.needsReopen, true)
    }

}

extension IOSWebMountSessionToolTests {
    private func pageHost() -> (IOSWebMountController, MockWebMountRuntime) {
        let defaults = isolatedDefaults()
        let settings = IOSWebMountSettings(userDefaults: defaults)
        settings.globalEnabled = true
        let runtime = MockWebMountRuntime(sessionId: UUID().uuidString)
        runtime.waitMatched = true
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        runtime.webView = WKWebView(frame: .zero, configuration: configuration)
        let host = IOSWebMountController(registry: IOSWebMountRegistry(userDefaults: defaults), settings: settings,
            cookieStore: MockWebMountCookieStore(), runtime: MockWebMountRuntime(), runtimeFactory: { runtime },
            resolveHost: { _ in ["93.184.216.34"] })
        return (host, runtime)
    }

    func testPageCatalogAndStrictInputs() async throws {
        XCTAssertEqual(ChatStaticToolDeclarationCache.webMountTools.filter { $0.name == "read_page" }.count, 1)
        XCTAssertTrue(IOSTaintEgressGate.isUntrustedSource("read_page"))
        XCTAssertTrue(IOSWebMountURLPolicy.allowsUnlistedPublicHost(toolName: "read_page", mode: .dailyAuto, isUserApproved: false))
        let (host, runtime) = pageHost()
        let context = IOSWebMountExecutionContext(runId: "run", conversationId: "owner")
        for input in [#"{"url":"https://github.com/story"}"#, #"{"url":"https://example.org/?sig=secret"}"#,
                      #"{"url":"https://example.org/","click":"a"}"#, #"{"url":"http://127.0.0.1/"}"#] {
            let output = await host.execute(toolName: "read_page", input: input, isUserInitiated: true, context: context,
                                            allowUnlistedHosts: true)
            XCTAssertEqual(try jsonObject(output)["ok"] as? Bool, false)
            XCTAssertFalse(output.contains("secret"))
        }
        XCTAssertTrue(runtime.openedURLs.isEmpty)
    }

    func testPageReadOnlyScrollAndElementVersion() async throws {
        let (host, runtime) = pageHost()
        let context = IOSWebMountExecutionContext(runId: "run", conversationId: "owner")
        var reads = 0
        runtime.pageExtraction = { mode in
            if mode == "snapshot" { return [:] }
            reads += 1
            let first = ["text": "第一段", "tag": "p", "ref": "wm:doc:1"]
            let second = ["text": "口令是橙色", "tag": "p", "ref": "wm:doc:2"]
            return ["text": "第一段\n口令是橙色", "rows": reads == 1 ? [first] : [first, second], "more": reads == 1]
        }
        let input = #"{"url":"https://example.org/story","question":"口令"}"#
        let first = try jsonObject(await host.execute(toolName: "read_page", input: input, isUserInitiated: false,
            context: context, allowUnlistedHosts: true))
        let ref = try XCTUnwrap(first["source_ref"] as? String)
        XCTAssertEqual(reads, 2)
        let excerpt = try XCTUnwrap(first["excerpt"] as? String)
        XCTAssertEqual(excerpt.components(separatedBy: "第一段").count, 2)
        XCTAssertTrue(excerpt.contains("橙色"))
        let next = #"{"url":"https://example.org/story","focus":"element:wm:doc:2","source_ref":"\#(ref)"}"#
        let read = try jsonObject(await host.execute(toolName: "read_page", input: next, isUserInitiated: false,
            context: context, allowUnlistedHosts: true))
        XCTAssertEqual(read["source_ref"] as? String, ref)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(read["excerpt"] as? String, "[element:wm:doc:2] 口令是橙色")
        runtime.documentId = "changed"
        let stale = try jsonObject(await host.execute(toolName: "read_page", input: next, isUserInitiated: false,
            context: context, allowUnlistedHosts: true))
        XCTAssertEqual(stale["ok"] as? Bool, false)
        XCTAssertEqual(stale["excerpt"] as? String, "")
        XCTAssertNil(stale["source_ref"])
        XCTAssertEqual(runtime.openedURLs.count, 1)
    }

    func testPageVisualPermissionMixedMediaAndLoginWall() async throws {
        let (host, runtime) = pageHost()
        let context = IOSWebMountExecutionContext(runId: "run", conversationId: "owner")
        runtime.pageExtraction = { mode in
            if mode == "snapshot" { return ["visual_candidates": [["ref":"wm:doc:2", "tag":"img", "alt":"说明"]]] }
            return ["text":"正文", "media":["https://youtu.be/abcdefghijk"], "rows":[
                ["tag":"p", "ref":"wm:doc:1", "text":"正文"], ["tag":"img", "ref":"wm:doc:2", "text":"说明"]]]
        }
        var images = 0, videos = 0
        func read(_ question: String, approved: Bool) async -> String {
            await host.execute(toolName: "read_page", input: #"{"url":"https://example.org/story","question":"\#(question)"}"#,
                isUserInitiated: approved, context: context, allowUnlistedHosts: true, pageVideo: { url, question, focus in
                    XCTAssertEqual(question, "图片和视频画面")
                    XCTAssertTrue(IOSWatchVideo.Request(question: question).needsFrames)
                    XCTAssertNil(focus)
                    videos += 1
                    XCTAssertEqual(url.absoluteString, "https://www.youtube.com/watch?v=abcdefghijk")
                    return nil
                }, visualRead: { capture, _ in
                    images += 1
                    XCTAssertFalse(capture.data.isEmpty)
                    return "看到了绿色"
                })
        }
        let ordinary = await read("正文", approved: true)
        XCTAssertTrue(ordinary.contains("配图说明"))
        let denied = await read("图片", approved: false)
        XCTAssertFalse(denied.contains("images"))
        XCTAssertEqual(images, 0)
        XCTAssertEqual(videos, 0)
        let mixed = await read("图片和视频画面", approved: true)
        XCTAssertTrue(mixed.contains("正文") && mixed.contains("看到了绿色") && mixed.contains("images"))
        XCTAssertFalse(mixed.contains("base64"))
        XCTAssertEqual(images, 1)
        XCTAssertEqual(videos, 1)
        XCTAssertNotNil(try jsonObject(mixed)["source_ref"])
        runtime.pageRevision += 1
        runtime.pageExtraction = { _ in ["text":"请先登录 Cookie: abc=secret"] }
        let wall = await read("图片和视频", approved: true)
        XCTAssertEqual(try jsonObject(wall)["ok"] as? Bool, false)
        XCTAssertFalse(wall.contains("secret"))
        XCTAssertEqual(images, 1)
        XCTAssertEqual(videos, 1)
    }

    func testPageKeepsBoundTextAfterSlowVideoWithoutRenewingControl() async throws {
        var clock: Int64 = 1000
        let runtime = MockWebMountRuntime()
        runtime.waitMatched = true
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        runtime.webView = WKWebView(frame: .zero, configuration: configuration)
        runtime.pageExtraction = { _ in ["text":"原文", "media":["https://youtu.be/abcdefghijk"]] }
        let defaults = isolatedDefaults()
        let controller = IOSWebMountController(registry: IOSWebMountRegistry(userDefaults: defaults),
            settings: IOSWebMountSettings(userDefaults: defaults), cookieStore: MockWebMountCookieStore(),
            runtime: MockWebMountRuntime(), runtimeFactory: { runtime }, sessionNowMillis: { clock },
            resolveHost: { _ in ["93.184.216.34"] })
        let text = await controller.execute(toolName: "read_page", input: #"{"url":"https://example.org/story","question":"视频"}"#,
            isUserInitiated: false, context: .init(runId: "r", conversationId: "a"), allowUnlistedHosts: true,
            pageVideo: { _, _, _ in clock += 150_000; return nil })
        XCTAssertTrue(text.contains("原文"))
        let record = try XCTUnwrap(controller.sessionStore.record(sessionId: runtime.snapshot.sessionId))
        XCTAssertEqual(record.controlOwner, .none)
    }

    func testPageRefCannotCrossConversationsOrDisabledStation() async throws {
        let host = makeWebMountController(globalEnabled: true)
        host.registry.setEnabled(id: "github", enabled: true)
        func read(_ owner: String, ref: String? = nil) async throws -> [String: Any] {
            var args = ["url":"https://github.com/story"]
            args["source_ref"] = ref
            return try jsonObject(await host.execute(toolName: "read_page", input: IOSWebMountController.json(args),
                isUserInitiated: false, context: .init(runId: owner, conversationId: owner)))
        }
        let first = try await read("a")
        let ref = try XCTUnwrap(first["source_ref"] as? String)
        let other = try await read("b", ref: ref)
        XCTAssertNotEqual(other["source_ref"] as? String, ref)
        host.registry.setEnabled(id: "github", enabled: false)
        let revoked = try await read("a", ref: ref)
        XCTAssertEqual(revoked["ok"] as? Bool, false)
        XCTAssertNil(revoked["source_ref"])
    }

    func testPagePluginRequiresExplicitActionAndDomain() {
        func denial(actions: [String], domains: [String] = ["example.org"]) -> String? {
            let broker = IOSPluginCapabilityBroker(pluginId: "example", primitiveTools: ["read_page"],
                capabilities: .init(networkDomains: domains, webMountActions: actions))
            return broker.authorize(tool: "read_page", argumentsJSON: #"{"url":"https://example.org/story"}"#)
        }
        XCTAssertNotNil(denial(actions: []))
        XCTAssertNotNil(denial(actions: ["wm_open"]))
        XCTAssertNotNil(denial(actions: ["read_page"], domains: []))
        XCTAssertNil(denial(actions: ["read_page"]))
    }

    func testPageRedirectRechecksFinalHostAndKeepsVisitorCacheIsolated() async throws {
        let (host, runtime) = pageHost()
        let store = try XCTUnwrap(runtime.webView?.configuration.websiteDataStore.httpCookieStore)
        runtime.openResultOverride = .init(sessionId: runtime.snapshot.sessionId, status: .ready,
            requestedURL: "https://example.org/story", currentURL: "https://www.example.org/story", title: "文章",
            estimatedProgress: 1, canGoBack: false, canGoForward: false, error: nil, updatedAtMillis: 0)
        runtime.pageExtraction = { mode in
            if mode == "snapshot" { return ["visual_candidates": [["tag": "img", "ref": "wm:doc:1"]]] }
            return ["text":"正文", "media":["https://youtu.be/abcdefghijk"]]
        }
        var images = 0, videos = 0
        func read(_ ref: String? = nil) async throws -> VideoReading.Report {
            var args = ["url":"https://example.org/story", "question":"图片和视频"]
            args["source_ref"] = ref
            let raw = await host.execute(toolName: "read_page", input: IOSWebMountController.json(args), isUserInitiated: true,
                context: .init(runId: "r", conversationId: "owner"), allowUnlistedHosts: true,
                pageVideo: { _, _, _ in videos += 1; return nil }, visualRead: { _, _ in images += 1; return "已读图" })
            return try JSONDecoder().decode(VideoReading.Report.self, from: Data(raw.utf8))
        }
        func cookie(_ name: String) throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.domain:"www.example.org", .name:name, .value:"test", .path:"/"]))
        }
        let plain = try await read()
        let ref = try XCTUnwrap(plain.source_ref)
        for name in ["_ga", "_gid", "__cf_bm", "lang", "theme"] { await store.setCookie(try cookie(name)) }
        let guest = try await read(ref)
        XCTAssertNotNil(guest.source_ref)
        XCTAssertNotEqual(guest.source_ref, ref)
        XCTAssertEqual(images, 2)
        XCTAssertEqual(videos, 2)
        for name in ["session", "unknown"] {
            let value = try cookie(name)
            await store.setCookie(value)
            let privatePage = try await read(guest.source_ref)
            XCTAssertTrue(privatePage.evidence.contains("text"))
            XCTAssertFalse(privatePage.evidence.contains("images"))
            XCTAssertEqual(images, 2)
            XCTAssertEqual(videos, 2)
            await store.deleteCookie(value)
        }
        var anonymous = try XCTUnwrap(IOSWebMountSite.seeds().first { $0.authKind == .anonymous })
        anonymous.loginCookieName = "theme"
        XCTAssertFalse(IOSWebMountURLPolicy.isAnonymousReadingSession(site: anonymous, cookies: [try cookie("theme")]))
        runtime.webView = nil
        _ = try await read()
        XCTAssertEqual(images, 2)
        XCTAssertEqual(videos, 2)
    }

    func testPageCredentialGroupsCannotReturnFromDOMOrCache() async throws {
        let (host, runtime) = pageHost()
        let codes = ["A1B2C3D4E5F6G7H8J9K0", "K9J8H7G6F5E4D3C2B1A0"]
        var reads = 0
        runtime.pageExtraction = { mode in
            reads += 1
            XCTAssertEqual(mode, "readable")
            return ["text": "Recovery codes\n" + codes.joined(separator: "\n\n") + "\n可读正文",
                    "rows": codes.enumerated().map { ["tag":"p", "ref":"wm:doc:\($0.offset)", "text":$0.element] }]
        }
        var args = ["url":"https://example.org/codes"]
        for _ in 0..<2 {
            let raw = await host.execute(toolName: "read_page", input: IOSWebMountController.json(args), isUserInitiated: true,
                context: .init(runId: "r", conversationId: "owner"), allowUnlistedHosts: true)
            XCTAssertTrue(raw.contains("可读正文") && raw.contains("已隐去"))
            for code in codes { XCTAssertFalse(raw.contains(code)) }
            args["source_ref"] = try XCTUnwrap(try jsonObject(raw)["source_ref"] as? String)
        }
        XCTAssertEqual(reads, 1)
    }

    func testPageFourthURLReusesOnlyIdleReadingSession() async throws {
        let defaults = isolatedDefaults()
        let original = MockWebMountRuntime()
        let host = IOSWebMountController(registry: IOSWebMountRegistry(userDefaults: defaults),
            settings: IOSWebMountSettings(userDefaults: defaults), cookieStore: MockWebMountCookieStore(),
            runtime: original, runtimeFactory: { MockWebMountRuntime() }, resolveHost: { _ in ["93.184.216.34"] })
        let sessions = host.sessionStore
        func read(_ number: Int) async throws -> Bool {
            let raw = await host.execute(toolName: "read_page", input: #"{"url":"https://example.org/\#(number)"}"#,
                isUserInitiated: false, context: .init(runId: "r", conversationId: "owner"), allowUnlistedHosts: true)
            return try jsonObject(raw)["ok"] as? Bool == true
        }
        for index in 1...2 { let ok = try await read(index); XCTAssertTrue(ok) }
        let tabs = sessions.activeRecords.filter { !$0.isCurrent }
        XCTAssertEqual(tabs.count, 2)
        let user = try XCTUnwrap(tabs.first)
        let other = try XCTUnwrap(tabs.last)
        _ = try sessions.acquireUserControl(sessionId: user.id)
        for index in 3...4 { let ok = try await read(index); XCTAssertTrue(ok) }
        XCTAssertEqual(sessions.record(sessionId: user.id)?.redactedURL, user.redactedURL)
        XCTAssertEqual(sessions.record(sessionId: other.id)?.redactedURL, "https://example.org/4")
        XCTAssertTrue(original.openedURLs.isEmpty)
        sessions.beginToolUse(sessionId: other.id)
        let busy = try await read(5)
        sessions.endToolUse(sessionId: other.id)
        XCTAssertFalse(busy)
        XCTAssertTrue(sessions.runtimeIfPresent(sessionId: original.snapshot.sessionId) === original)
        sessions.releaseAgentOwnership(runId: "r")
        let released = try await read(6)
        XCTAssertTrue(released)
        XCTAssertEqual(sessions.activeRecords.count, 3)
    }

    func testPageTimeFocusNeedsVideoEvidence() async throws {
        let (host, runtime) = pageHost()
        runtime.pageExtraction = { _ in ["text":"正文", "media":["https://youtu.be/abcdefghijk"]] }
        var called = false
        let raw = await host.execute(toolName: "read_page",
            input: #"{"url":"https://example.org/clip","focus":"time:3-8","question":"画面是什么"}"#,
            isUserInitiated: false, context: .init(runId: "r", conversationId: "owner"), allowUnlistedHosts: true,
            pageVideo: { _, question, focus in
                called = true
                XCTAssertEqual(question, "画面是什么")
                XCTAssertEqual(focus, "time:3-8")
                return nil
            })
        XCTAssertTrue(called)
        XCTAssertEqual(try jsonObject(raw)["ok"] as? Bool, false)
        XCTAssertTrue(raw.contains("正文") && raw.contains("未能读取"))
    }

    func testPageBridgeReadsStaticDisclosureWithoutClickingOrRunningPageInstructions() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        web.loadHTMLString("""
          <article><h1>说明</h1><p>第一段</p><details ontoggle="window.clicked=true"><summary>展开</summary>
          <p>折叠正文</p></details><details><summary>提交</summary><button>购买</button><p>隐藏交易</p></details></article>
          """, baseURL: URL(string: "https://example.org/"))
        for _ in 0..<100 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let raw = try await web.evaluateJavaScript(IOSWebMountBridgeScripts.readingSections,
            contentWorld: IOSWebMountWKRuntime.automationContentWorld)
        let output = try XCTUnwrap(raw as? String)
        XCTAssertTrue(output.contains("第一段") && output.contains("折叠正文"), output)
        XCTAssertFalse(output.contains("隐藏交易"))
        let changed = try await web.evaluateJavaScript("!!window.clicked || document.querySelector('details').open")
        XCTAssertEqual(changed as? Bool, false)
    }
}
