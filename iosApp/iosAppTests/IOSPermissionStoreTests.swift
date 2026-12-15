import XCTest
@testable import iosApp

@MainActor
final class IOSPermissionStoreTests: XCTestCase {
    func testOnlyUnsupportedCapabilitiesAreForcedDisabled() throws {
        let store = IOSPermissionStore(userDefaults: isolatedDefaults())
        let unsupported = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "android.sms.read" }
        )
        let entitlement = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.health.read" }
        )
        let direct = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.location.when_in_use" }
        )

        store.setPolicy(.askEveryTime, for: unsupported)
        XCTAssertEqual(store.policy(for: unsupported), .disabled)
        XCTAssertEqual(store.availablePolicies(for: unsupported), [.disabled])

        XCTAssertTrue(store.availablePolicies(for: entitlement).contains(.askEveryTime))
        XCTAssertTrue(store.availablePolicies(for: direct).contains(.askEveryTime))
    }

    func testHighAndFreshPresenceCapabilitiesDoNotOfferRunScopedReuse() throws {
        let camera = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.camera.capture" }
        )
        XCTAssertFalse(IOSPermissionStore.availablePolicies(for: camera).contains(.allowOncePerRun))
    }

    func testRunScopedReuseIsNotOfferedUntilRunScopeExists() throws {
        let photos = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.photos.library_read" }
        )
        XCTAssertFalse(IOSPermissionStore.availablePolicies(for: photos).contains(.allowOncePerRun))
    }

    func testPolicyPersistsAndUnsafeRunScopedPolicyIsNormalized() throws {
        let defaults = isolatedDefaults()
        let storageKey = "test.permissionPolicies"
        let fileCapability = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.files.selected_read" }
        )

        var raw = defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
        raw["unknown.capability"] = IOSAgentPermissionPolicy.askEveryTime.rawValue
        raw[fileCapability.id] = IOSAgentPermissionPolicy.allowOncePerRun.rawValue
        defaults.set(raw, forKey: storageKey)

        let firstStore = IOSPermissionStore(userDefaults: defaults, storageKey: storageKey)
        XCTAssertEqual(firstStore.policy(for: fileCapability), .askEveryTime)

        firstStore.setPolicy(.allowOncePerRun, for: fileCapability)

        let secondStore = IOSPermissionStore(userDefaults: defaults, storageKey: storageKey)
        XCTAssertEqual(secondStore.policy(for: fileCapability), .askEveryTime)

        let persisted = try XCTUnwrap(defaults.dictionary(forKey: storageKey) as? [String: String])
        XCTAssertNil(persisted["unknown.capability"])
        XCTAssertEqual(persisted[fileCapability.id], IOSAgentPermissionPolicy.askEveryTime.rawValue)
    }

    func testDefaultPolicyMigrationRestoresLegacyDisabledValueOnlyOnce() throws {
        let defaults = isolatedDefaults()
        let storageKey = "test.permissionPolicies.migration"
        let capability = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.local.ambershell" }
        )
        defaults.set(
            [capability.id: IOSAgentPermissionPolicy.disabled.rawValue],
            forKey: storageKey
        )

        let migrated = IOSPermissionStore(
            capabilities: [capability],
            userDefaults: defaults,
            storageKey: storageKey,
            defaultPolicyMigrationIds: [capability.id],
            taskStore: nil
        )
        XCTAssertEqual(migrated.policy(for: capability), .askEveryTime)

        migrated.setPolicy(.disabled, for: capability)
        let reloaded = IOSPermissionStore(
            capabilities: [capability],
            userDefaults: defaults,
            storageKey: storageKey,
            defaultPolicyMigrationIds: [capability.id],
            taskStore: nil
        )
        XCTAssertEqual(reloaded.policy(for: capability), .disabled)
    }

    func testUnavailableBuildPreservesSavedIshPolicyWithoutMakingItExecutable() throws {
        let defaults = isolatedDefaults()
        let storageKey = "test.permissionPolicies.buildSwitch"
        let supported = embeddedIshCapability(status: .supported)
        let unsupported = embeddedIshCapability(status: .unsupported)
        let unrelated = try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == "ios.local.ambershell" })
        defaults.set([supported.id: IOSAgentPermissionPolicy.askEveryTime.rawValue], forKey: storageKey)

        let unavailableBuild = IOSPermissionStore(
            capabilities: [unsupported, unrelated],
            userDefaults: defaults,
            storageKey: storageKey,
            taskStore: nil
        )
        XCTAssertEqual(unavailableBuild.policy(for: unsupported), .disabled)
        // Saving an unrelated setting must not replace a temporarily unavailable runtime's choice.
        unavailableBuild.setPolicy(.disabled, for: unrelated)
        XCTAssertEqual(defaults.dictionary(forKey: storageKey)?[supported.id] as? String, "askEveryTime")

        let availableBuild = IOSPermissionStore(
            capabilities: [supported, unrelated],
            userDefaults: defaults,
            storageKey: storageKey,
            taskStore: nil
        )
        XCTAssertEqual(availableBuild.policy(for: supported), .askEveryTime)
        availableBuild.setPolicy(.disabled, for: supported)
        let unavailableAgain = IOSPermissionStore(
            capabilities: [unsupported, unrelated],
            userDefaults: defaults,
            storageKey: storageKey,
            taskStore: nil
        )
        unavailableAgain.setPolicy(.askEveryTime, for: unrelated)
        let availableAgain = IOSPermissionStore(
            capabilities: [supported, unrelated],
            userDefaults: defaults,
            storageKey: storageKey,
            taskStore: nil
        )
        XCTAssertEqual(availableAgain.policy(for: supported), .disabled)
    }

    func testApprovalRecordsPersistAndRedactSensitiveValues() throws {
        let defaults = isolatedDefaults()
        let store = IOSPermissionStore(userDefaults: defaults, taskStore: nil)

        store.recordApproval(
            capabilityId: "ios.remote.command",
            toolName: "remote_command_run",
            action: .allowed,
            reason: "password=secret token=abc123",
            runId: "run-1",
            scopeDigest: "scope-digest",
            payloadDigest: "payload-digest",
            policyDigest: "policy-digest"
        )

        let reloaded = IOSPermissionStore(userDefaults: defaults, taskStore: nil)
        let record = try XCTUnwrap(reloaded.latestApproval(
            for: try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == "ios.remote.command" })
        ))

        XCTAssertEqual(record.action, .allowed)
        XCTAssertEqual(record.toolName, "remote_command_run")
        XCTAssertFalse(record.reason.contains("secret"))
        XCTAssertFalse(record.reason.contains("abc123"))
        XCTAssertEqual(record.scopeDigest, "scope-digest")
        XCTAssertEqual(record.payloadDigest, "payload-digest")
        XCTAssertEqual(record.policyDigest, "policy-digest")
    }

    func testHighRiskAdvancedCapabilitiesDoNotOfferRunScopedReuse() throws {
        let mcp = try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == "ios.mcp.tool_call" })
        let remote = try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == "ios.remote.command" })

        XCTAssertEqual(mcp.risk, .high)
        XCTAssertEqual(remote.risk, .high)
        XCTAssertFalse(IOSPermissionStore.availablePolicies(for: mcp).contains(.allowOncePerRun))
        XCTAssertFalse(IOSPermissionStore.availablePolicies(for: remote).contains(.allowOncePerRun))
    }

    func testFourTierAndThreeModePolicyResolverFixesAutoApproveLeaks() throws {
        // 完全托管（即使仅开 highRiskAutoApprove）向下兼容 L1 + L2，单项残留 askEveryTime 不再覆盖。
        XCTAssertEqual(
            IOSExecutionApprovalMode.resolved(globalAutoApprove: false, highRiskAutoApprove: true),
            .fullAutonomy
        )
        XCTAssertTrue(IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: .l1RoutineLocalWrite,
            capabilityPolicy: .askEveryTime,
            globalAutoApprove: false,
            highRiskAutoApprove: true
        ))
        XCTAssertTrue(IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: .l2HighRiskExternal,
            capabilityPolicy: .askEveryTime,
            globalAutoApprove: false,
            highRiskAutoApprove: true
        ))
        // 显式 disabled 仍硬拒绝；L3（ask_user / theme_pack_import）在完全托管下永不自动放行。
        XCTAssertFalse(IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: .l2HighRiskExternal,
            capabilityPolicy: .disabled,
            globalAutoApprove: true,
            highRiskAutoApprove: true
        ))
        XCTAssertEqual(IOSToolApprovalPolicyResolver.tier(forToolName: "ask_user"), .l3HumanInteractionOnly)
        XCTAssertEqual(IOSToolApprovalPolicyResolver.tier(forToolName: "theme_pack_import"), .l3HumanInteractionOnly)
        XCTAssertFalse(IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: .l3HumanInteractionOnly,
            capabilityPolicy: .autoApproveHighRisk,
            globalAutoApprove: true,
            highRiskAutoApprove: true
        ))
        // 日程/提醒创建与完成是本地可逆写，归 L1；修改/删除仍为 L2；健康摘要读取为 L1。
        XCTAssertEqual(
            IOSToolApprovalPolicyResolver.tier(forToolName: IOSAppleAgentToolCatalog.calendarEventCreate),
            .l1RoutineLocalWrite
        )
        XCTAssertEqual(
            IOSToolApprovalPolicyResolver.tier(forToolName: IOSAppleAgentToolCatalog.calendarEventDelete),
            .l2HighRiskExternal
        )
        XCTAssertEqual(
            IOSToolApprovalPolicyResolver.tier(forToolName: IOSHealthAgentToolCatalog.toolName),
            .l1RoutineLocalWrite
        )
        // Jev 智能风控拦截默认关闭。
        XCTAssertEqual(IOSJevSettings().mode(for: .autoApprovalGate), .off)
        XCTAssertEqual(IOSJevSettings().effectiveMode(for: .autoApprovalGate), .off)
    }

    func testMemoryWriteAndWorkspaceAllowUnderFullAutonomyWithoutGlobalFlag() async throws {
        let defaults = isolatedDefaults()
        let permissionStore = IOSPermissionStore(userDefaults: defaults, taskStore: nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let executor = IOSLocalToolExecutor(
            permissionStore: permissionStore,
            documentStore: DocumentAccessStore(),
            workspaceStore: IOSWorkspaceStore(baseDirectory: root)
        )
        let memoryCapability = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.agent.memory_write" }
        )
        let workspaceWriteCapability = try XCTUnwrap(
            IOSCapabilityRegistry.capabilities.first { $0.id == "ios.workspace.file_write" }
        )
        let snapshot = IOSExecutionPolicySnapshot(
            capabilityPolicies: [
                memoryCapability.id: IOSAgentPermissionPolicy.askEveryTime.rawValue,
                workspaceWriteCapability.id: IOSAgentPermissionPolicy.askEveryTime.rawValue
            ],
            globalAutoApproveEnabled: false,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false,
            webSearchEnabled: false
        )
        let writePolicy = executor.memoryToolWritePolicy(
            input: #"{"action":"add","content":"prefer tea"}"#,
            isUserInitiated: false,
            executionPolicy: snapshot
        )
        XCTAssertEqual(writePolicy, .allow)
        let output = await executor.execute(executor.executionRequest(
            toolName: "workspace_file_write",
            operation: #"{"path":"/workspace/mode.txt","content":"full autonomy"}"#,
            isUserInitiated: false,
            executionPolicy: snapshot
        ))
        guard case .workspaceResult(let result) = output else {
            return XCTFail("Workspace write should execute without a prompt: \(output)")
        }
        XCTAssertEqual(ChatToolCallParsing.jsonObject(result)?["ok"] as? Bool, true, result)

        let disabledSnapshot = IOSExecutionPolicySnapshot(
            capabilityPolicies: [memoryCapability.id: IOSAgentPermissionPolicy.disabled.rawValue],
            globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false,
            webSearchEnabled: false
        )
        let deniedPolicy = executor.memoryToolWritePolicy(
            input: #"{"action":"add","content":"prefer tea"}"#,
            isUserInitiated: false,
            executionPolicy: disabledSnapshot
        )
        guard case .denied = deniedPolicy else {
            return XCTFail("Expected explicit disabled policy to stay denied, got \(deniedPolicy)")
        }
    }

    func testHealthSummaryReadTypesAlignWithAgentSummaryTool() {
        XCTAssertEqual(
            IOSHealthSummaryReadTypes.localizedDataNames,
            ["活动与体能训练", "心率、HRV 与体征", "睡眠分期", "身体指标与营养正念"]
        )
        #if canImport(HealthKit)
        XCTAssertGreaterThanOrEqual(IOSHealthSummaryReadTypes.allReadTypes.count, 30)
        #endif
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "app.amber.ios.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func embeddedIshCapability(status: IOSCapabilityStatus) -> IOSPlatformCapability {
        IOSPlatformCapability(
            id: "ios.embedded.ish_runtime", title: "Embedded iSH", summary: "Build-dependent runtime",
            domain: .networkAndConnectivity, status: status, risk: .high,
            requestKind: status == .supported ? .foregroundSession : .unsupported,
            requestEntryPoint: "ios_ish_execute", uiActionNames: [],
            modelToolNames: status == .supported ? ["ios_ish_execute"] : [],
            blockedToolNames: [], unavailableReason: nil, requiredInfoPlistKeys: [],
            requiredEntitlements: [], requiredBackgroundModes: [], requiredExtensionTargets: [],
            defaultEnabled: true, canOpenSettings: false,
            gate: IOSPlatformToolGate(requiresFreshUserPresence: true, allowRunScopedReuse: false, allowGlobalAutoApproval: false)
        )
    }

    // MARK: - Harness 去护栏共识 Q1

    func testExplicitRiskTierTable() {
        let tier = IOSToolApprovalPolicyResolver.tier(forToolName:)
        // L0 设备内纯只读
        XCTAssertEqual(tier(IOSAppleAgentToolCatalog.calendarEventsList), .l0ReadOnly)
        XCTAssertEqual(tier(IOSAppleAgentToolCatalog.remindersList), .l0ReadOnly)
        XCTAssertEqual(tier("workspace_file_read"), .l0ReadOnly)
        XCTAssertEqual(tier(IOSWeatherToolCatalog.toolName), .l0ReadOnly)
        // L1 公开网络只读
        XCTAssertEqual(tier("search_web"), .l1RoutineLocalWrite)
        XCTAssertEqual(tier("scrape_web"), .l1RoutineLocalWrite)
        // L1 本地可逆写
        XCTAssertEqual(tier("workspace_file_write"), .l1RoutineLocalWrite)
        XCTAssertEqual(tier("workspace_file_edit"), .l1RoutineLocalWrite)
        XCTAssertEqual(tier(IOSAppleAgentToolCatalog.reminderCreate), .l1RoutineLocalWrite)
        XCTAssertEqual(tier(IOSAppleAgentToolCatalog.reminderComplete), .l1RoutineLocalWrite)
        // 删除、记忆写入、MCP 仍为 L2；人机交互为 L3
        XCTAssertEqual(tier("workspace_artifact_delete"), .l2HighRiskExternal)
        XCTAssertEqual(tier(IOSAppleAgentToolCatalog.reminderDelete), .l2HighRiskExternal)
        XCTAssertEqual(tier("memory_tool"), .l2HighRiskExternal)
        XCTAssertEqual(tier("mcp_call"), .l2HighRiskExternal)
        XCTAssertEqual(tier("ask_user"), .l3HumanInteractionOnly)
    }

    func testPublicSearchIsL1AutoInDailyAutoButAskedInCautious() {
        let l1 = IOSToolApprovalPolicyResolver.tier(forToolName: "search_web")
        XCTAssertTrue(IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: l1, capabilityPolicy: .askEveryTime, globalAutoApprove: true, highRiskAutoApprove: false
        ))
        XCTAssertFalse(IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: l1, capabilityPolicy: .askEveryTime, globalAutoApprove: false, highRiskAutoApprove: false
        ))
        // 记忆写入（L2）在日常自动下仍询问
        XCTAssertFalse(IOSToolApprovalPolicyResolver.shouldAutoApprove(
            tier: IOSToolApprovalPolicyResolver.tier(forToolName: "memory_tool"),
            capabilityPolicy: .askEveryTime, globalAutoApprove: true, highRiskAutoApprove: false
        ))
    }

    func testWorkspaceEditAutoApprovedInDailyAutoButDeleteStillAsks() async throws {
        let defaults = isolatedDefaults()
        let permissionStore = IOSPermissionStore(userDefaults: defaults, taskStore: nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let executor = IOSLocalToolExecutor(
            permissionStore: permissionStore,
            documentStore: DocumentAccessStore(),
            workspaceStore: IOSWorkspaceStore(baseDirectory: root)
        )
        let daily = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:], globalAutoApproveEnabled: true, highRiskAutoApproveEnabled: false,
            execJavaScriptEnabled: false, webSearchEnabled: true
        )
        func run(_ tool: String, _ input: String) async -> IOSLocalToolExecutionOutput {
            await executor.execute(IOSLocalToolExecutionRequest(
                toolName: tool, operation: input, scopeDigest: "", payloadDigest: "",
                isUserInitiated: false, runId: "r", conversationId: "c", executionPolicy: daily
            ))
        }
        if case .needsUserAction(let reason) = await run("workspace_file_write", #"{"path":"notes/a.md","content":"hi"}"#) {
            XCTFail("dailyAuto should auto-approve reversible workspace write: \(reason)")
        }
        guard case .needsUserAction = await run("workspace_artifact_delete", #"{"path":"notes/a.md"}"#) else {
            return XCTFail("workspace delete must still ask in dailyAuto")
        }
    }

    func testFreshInstallSeedsDailyAutoAndLegacyUserIsNotMigrated() throws {
        let fresh = isolatedDefaults()
        XCTAssertTrue(IOSExecutionApprovalModeDefaults.seedIfNeeded(in: fresh))
        XCTAssertEqual(
            IOSExecutionApprovalMode.resolved(
                globalAutoApprove: fresh.bool(forKey: IOSExecutionApprovalModeDefaults.globalAutoApproveKey),
                highRiskAutoApprove: fresh.bool(forKey: IOSExecutionApprovalModeDefaults.highRiskAutoApproveKey)
            ),
            .dailyAuto
        )
        // 只播种一次：用户之后改回谨慎档不会被再次覆盖。
        fresh.set(false, forKey: IOSExecutionApprovalModeDefaults.globalAutoApproveKey)
        XCTAssertFalse(IOSExecutionApprovalModeDefaults.seedIfNeeded(in: fresh))
        XCTAssertFalse(fresh.bool(forKey: IOSExecutionApprovalModeDefaults.globalAutoApproveKey))

        // 存量用户：已有任何 app.amber.* 持久化 → 不改信任档。
        let legacy = isolatedDefaults()
        legacy.set(Data(), forKey: "app.amber.ios.settings")
        XCTAssertFalse(IOSExecutionApprovalModeDefaults.seedIfNeeded(in: legacy))
        XCTAssertNil(legacy.object(forKey: IOSExecutionApprovalModeDefaults.globalAutoApproveKey))
        XCTAssertNil(legacy.object(forKey: IOSExecutionApprovalModeDefaults.highRiskAutoApproveKey))
    }
}
