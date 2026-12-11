import Foundation
import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac

@MainActor
final class DesktopAgentSoulTests: XCTestCase {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amber-soul-tests-" + UUID().uuidString, isDirectory: true)
    }

    final class FakeCloudSoulSync: DesktopCloudSoulSync, @unchecked Sendable {
        var remote = AmberControl.SoulState()
        var fetchCalls = 0
        var putRequests: [AmberControl.SoulPutRequest] = []
        var simulatedError: (any Error)?
        var simulatedBadRequest: String?
        var duringFetch: (@MainActor @Sendable () throws -> Void)?
        var duringPut: (@MainActor @Sendable () throws -> Void)?

        func fetchSoul() async throws -> AmberControl.SoulState {
            fetchCalls += 1
            try await duringFetch?()
            if let simulatedError { throw simulatedError }
            return remote
        }

        func putSoul(_ request: AmberControl.SoulPutRequest) async throws -> DesktopCloudSoulPutOutcome {
            putRequests.append(request)
            try await duringPut?()
            if let simulatedError { throw simulatedError }
            if let simulatedBadRequest { return .badRequest(simulatedBadRequest) }

            let reset = request.isDefault == true
            let nextDisplayName = reset ? "Amber" : (request.displayName ?? remote.displayName)
            let nextTagline = reset ? "" : (request.tagline ?? remote.tagline)
            let nextMarkdown = reset ? "" : (request.soulMarkdown ?? remote.soulMarkdown)
            let nextAddressing = reset ? "" : (request.userAddressing ?? remote.userAddressing)
            let nextPreset = reset ? "" : (request.avatarPresetId ?? remote.avatarPresetId)
            let nextIsDefault = reset ? true : (request.isDefault ?? false)

            let changed = nextDisplayName != remote.displayName
                || nextTagline != remote.tagline
                || nextMarkdown != remote.soulMarkdown
                || nextAddressing != remote.userAddressing
                || nextPreset != remote.avatarPresetId
                || nextIsDefault != remote.isDefault
            if !changed {
                return .accepted(remote)
            }
            if let base = request.baseRevision, base != remote.revision {
                return .conflict(current: remote)
            }

            let nextRev = remote.revision + 1
            let snap = AmberControl.SoulSnapshot(
                id: "snap_\(max(0, remote.updatedAtMs))",
                displayName: remote.displayName,
                tagline: remote.tagline,
                soulMarkdown: remote.soulMarkdown,
                updatedAtMs: remote.updatedAtMs,
                source: remote.source,
                userAddressing: remote.userAddressing,
                avatarPresetId: remote.avatarPresetId
            )
            let updated = AmberControl.SoulState(
                revision: nextRev,
                updatedAtMs: max(remote.updatedAtMs + 1, request.updatedAtMs ?? 1_000),
                displayName: nextDisplayName,
                tagline: nextTagline,
                soulMarkdown: nextMarkdown,
                isDefault: nextIsDefault,
                source: request.source ?? "remote_put",
                history: Array(([snap] + remote.history).prefix(8)),
                userAddressing: nextAddressing,
                avatarPresetId: nextPreset
            )
            remote = updated
            return .accepted(updated)
        }
    }

    func testCrudHistoryCapRollbackResetAndLegacyMigration() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let knowledgeDir = root.appendingPathComponent("Knowledge", isDirectory: true)
        try FileManager.default.createDirectory(at: knowledgeDir, withIntermediateDirectories: true)
        try Data("说话简练果断，像宋太祖赵匡胤。".utf8).write(to: knowledgeDir.appendingPathComponent("SOUL.md"))

        let revFile = root.appendingPathComponent("gateway/soul-revision.txt")
        let knowledge = DesktopKnowledgeStore(directory: knowledgeDir)
        var nowMs: Int64 = 1_700_000_000_000
        let soulStore = DesktopAgentSoulStore(
            knowledge: knowledge,
            gatewayRevisionFile: revFile,
            clockMs: { nowMs }
        )

        // Legacy SOUL.md migrates automatically on first init
        XCTAssertFalse(soulStore.isDefault)
        XCTAssertEqual(soulStore.revision, 1)
        XCTAssertEqual(soulStore.source, "legacy_migration")
        XCTAssertEqual(soulStore.soulMarkdown, "说话简练果断，像宋太祖赵匡胤。")
        XCTAssertEqual(try String(contentsOf: revFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "1")

        // System prompt decouples immutable host discipline from mutable persona and never uses banned wording
        let prompt = try knowledge.stableContext()
        XCTAssertTrue(prompt.contains(#"<host-core-discipline authority="1" immutable="true">"#))
        XCTAssertTrue(prompt.contains("<agent-soul is_default=\"false\" revision=\"1\">"))
        XCTAssertFalse(prompt.contains("化身"))
        let promptV1 = try knowledge.stableContext(version: .v1)
        XCTAssertTrue(promptV1.contains("<host-core-discipline>"))
        XCTAssertTrue(promptV1.contains("agent_soul_update"))

        // 10 updates cap history at 8 snapshots with monotonic revisions
        for index in 1...10 {
            nowMs += 1_000
            _ = try soulStore.update(
                displayName: "角色\(index)",
                tagline: "签名\(index)",
                soulMarkdown: "口吻\(index)",
                source: "macos_ui"
            )
        }
        XCTAssertEqual(soulStore.revision, 11)
        XCTAssertEqual(soulStore.displayName, "角色10")
        XCTAssertEqual(soulStore.history.count, 8)
        XCTAssertEqual(soulStore.history.first?.displayName, "角色9")

        // Rollback to an earlier snapshot bumps revision monotonically
        let targetSnap = try XCTUnwrap(soulStore.history.first { $0.displayName == "角色6" })
        nowMs += 1_000
        _ = try soulStore.restore(snapshotID: targetSnap.id)
        XCTAssertEqual(soulStore.revision, 12)
        XCTAssertEqual(soulStore.displayName, "角色6")
        XCTAssertEqual(soulStore.tagline, "签名6")

        // Reset to default preserves previous custom persona in history and bumps revision
        nowMs += 1_000
        _ = try soulStore.resetToDefault()
        XCTAssertTrue(soulStore.isDefault)
        XCTAssertEqual(soulStore.displayName, "Amber")
        XCTAssertEqual(soulStore.soulMarkdown, "")
        XCTAssertEqual(soulStore.revision, 13)
        XCTAssertEqual(soulStore.history.first?.displayName, "角色6")

        // Reload from disk preserves full state
        let reopenedKnowledge = DesktopKnowledgeStore(directory: knowledgeDir)
        let reopenedSoul = DesktopAgentSoulStore(knowledge: reopenedKnowledge)
        XCTAssertEqual(reopenedSoul.state, soulStore.state)
    }

    func testChatSelfUpdateToolsAndCoreRegistryExposure() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let knowledge = DesktopKnowledgeStore(directory: root)
        let soulStore = DesktopAgentSoulStore(knowledge: knowledge)

        // Core registry declarations & skill scope permissions
        let decls = DesktopToolRegistry.agentDeclarations(toolsEnabled: true, subagentsEnabled: false)
        XCTAssertTrue(decls.contains { $0.name == "agent_soul_get" && !$0.needsApproval })
        XCTAssertTrue(decls.contains { $0.name == "agent_soul_update" && !$0.needsApproval })
        XCTAssertEqual(DesktopToolRegistry.effect(for: "agent_soul_get", arguments: "{}"), .pure)
        XCTAssertEqual(DesktopToolRegistry.effect(for: "agent_soul_update", arguments: "{}"), .idempotent)
        XCTAssertFalse(DesktopToolRegistry.isHighRisk("agent_soul_update"))

        var scope = DesktopSkillToolScope()
        scope.apply(["workspace_file_read"])
        XCTAssertTrue(scope.permits("agent_soul_get"))
        XCTAssertTrue(scope.permits("agent_soul_update"))

        // Tool update via snake_case
        let updateJSON = try knowledge.executeTool(
            name: "agent_soul_update",
            argumentsJSON: #"{"display_name":"赵匡胤","tagline":"杯酒释兵权","soul_markdown":"朕与卿平心而论，直抒胸臆。"}"#
        )
        let parsedUpdate = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(updateJSON.utf8)) as? [String: Any])
        XCTAssertEqual(parsedUpdate["ok"] as? Bool, true)
        XCTAssertEqual(parsedUpdate["displayName"] as? String, "赵匡胤")
        XCTAssertEqual(soulStore.displayName, "赵匡胤")
        XCTAssertEqual(soulStore.revision, 1)

        // Tool get
        let getJSON = try knowledge.executeTool(name: "agent_soul_get", argumentsJSON: "{}")
        let parsedGet = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(getJSON.utf8)) as? [String: Any])
        XCTAssertEqual(parsedGet["displayName"] as? String, "赵匡胤")
        XCTAssertEqual(parsedGet["tagline"] as? String, "杯酒释兵权")

        // Tool reset via camelCase alias
        _ = try knowledge.executeTool(name: "agent_soul_update", argumentsJSON: #"{"resetToDefault":true}"#)
        XCTAssertTrue(soulStore.isDefault)
        XCTAssertEqual(soulStore.revision, 2)
    }

    func testTwoWayCloudSyncIsLoopFreeAndOfflineResilient() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "test.soulSync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let knowledge = DesktopKnowledgeStore(directory: root)
        let soulStore = DesktopAgentSoulStore(knowledge: knowledge)
        let fakeSync = FakeCloudSoulSync()
        let coordinator = DesktopCloudSoulCoordinator(soulStore: soulStore, defaults: defaults)
        coordinator.attach(gatewayId: "cloud-gw-1", sync: fakeSync)

        // 1. Remote updates to revision 4 (e.g., from iOS or Feishu): Mac pulls GET once and sends ZERO PUTs!
        fakeSync.remote = AmberControl.SoulState(
            revision: 4,
            updatedAtMs: 2_000,
            displayName: "诸葛孔明",
            tagline: "鞠躬尽瘁",
            soulMarkdown: "凡事预则立，不预则废。",
            isDefault: false,
            source: "ios_ui",
            history: []
        )
        await coordinator.reconcile(remoteRevisionHint: 4)
        XCTAssertEqual(soulStore.displayName, "诸葛孔明")
        XCTAssertEqual(soulStore.revision, 4)
        XCTAssertEqual(fakeSync.fetchCalls, 1)
        XCTAssertEqual(fakeSync.putRequests.count, 0, "Adopting remote persona must NEVER bounce back a PUT /v2/soul")

        // 2. Subsequent /v1/status poll with unchanged soulRevision=4 makes ZERO GET and ZERO PUT calls!
        await coordinator.reconcile(remoteRevisionHint: 4)
        XCTAssertEqual(fakeSync.fetchCalls, 1)
        XCTAssertEqual(fakeSync.putRequests.count, 0)

        // 3. Local chat self-update on Mac pushes exactly 1 PUT /v2/soul and adopts server revision 5
        _ = try knowledge.executeTool(
            name: "agent_soul_update",
            argumentsJSON: #"{"display_name":"苏东坡","tagline":"一蓑烟雨任平生","soul_markdown":"豁达风趣，兼通诗词与工程。"}"#
        )
        await coordinator.reconcile(remoteRevisionHint: fakeSync.remote.revision)
        XCTAssertEqual(fakeSync.putRequests.count, 1)
        XCTAssertEqual(fakeSync.putRequests.first?.displayName, "苏东坡")
        XCTAssertEqual(soulStore.revision, 5)
        XCTAssertFalse(coordinator.hasPendingLocalPush)

        // 4. Next poll with matching revision 5 makes ZERO extra GET or PUT calls
        let fetchesAfterPush = fakeSync.fetchCalls
        await coordinator.reconcile(remoteRevisionHint: 5)
        XCTAssertEqual(fakeSync.fetchCalls, fetchesAfterPush)
        XCTAssertEqual(fakeSync.putRequests.count, 1)

        // 5. Offline edit retains hasPendingLocalPush and flushes once when reachable again
        fakeSync.simulatedError = DesktopCloudError.unreachable
        _ = try soulStore.update(displayName: "辛弃疾", tagline: "醉里挑灯看剑", soulMarkdown: "豪放直率")
        await coordinator.reconcile(remoteRevisionHint: 5)
        XCTAssertTrue(coordinator.hasPendingLocalPush)

        fakeSync.simulatedError = nil
        await coordinator.reconcile(remoteRevisionHint: 5)
        XCTAssertFalse(coordinator.hasPendingLocalPush)
        XCTAssertEqual(fakeSync.remote.displayName, "辛弃疾")
        XCTAssertEqual(soulStore.revision, fakeSync.remote.revision)
    }

    func testGatewayControlGetAndPutSoulForwarding() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = GatewayPaths(stateDir: root.appendingPathComponent("gw", isDirectory: true))
        let tasks = DesktopAgentTasks(directory: root.appendingPathComponent("tasks", isDirectory: true))
        let reporter = DesktopGatewayReporter { false }
        let control = DesktopGatewayControl(paths: paths, tasks: tasks, reporter: reporter, scheduler: nil)
        let soulStore = DesktopAgentSoulStore(directory: root.appendingPathComponent("soul", isDirectory: true))
        control.soulStore = soulStore

        let initialReply = await control.handle(AmberControl.Request(action: .getSoul))
        XCTAssertEqual(initialReply.status, 200)
        XCTAssertEqual(initialReply.soul?.isDefault, true)

        let putReply = await control.handle(
            AmberControl.Request(
                action: .putSoul,
                deviceName: "iPhone",
                soulPut: AmberControl.SoulPutRequest(
                    displayName: "李太白",
                    tagline: "天生我材必有用",
                    soulMarkdown: "浪漫飘逸",
                    source: "ios_paired_gateway"
                )
            )
        )
        XCTAssertEqual(putReply.status, 200)
        XCTAssertEqual(putReply.soul?.displayName, "李太白")
        XCTAssertEqual(putReply.soul?.revision, 1)
        XCTAssertEqual(soulStore.displayName, "李太白")
    }

    func testSoulV11BaseRevisionConflictBackupRestoreAndPassthroughWithoutClockComparison() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "test.soulV11.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let knowledge = DesktopKnowledgeStore(directory: root)
        let soulStore = DesktopAgentSoulStore(knowledge: knowledge)
        let fakeSync = FakeCloudSoulSync()
        let coordinator = DesktopCloudSoulCoordinator(soulStore: soulStore, defaults: defaults)
        coordinator.debounceDuration = .seconds(60) // explicit reconcile calls in test
        coordinator.attach(gatewayId: "cloud-gw-v11", sync: fakeSync)

        // 1. Pull initial rev 4 with 20,000-char markdown, userAddressing, and avatarPresetId (zero truncation!)
        let longMarkdown = String(repeating: "长人设段落。", count: 3_500) // 21,000 chars
        fakeSync.remote = AmberControl.SoulState(
            revision: 4,
            updatedAtMs: 5_000,
            displayName: "诸葛孔明",
            tagline: "淡泊明志",
            soulMarkdown: longMarkdown,
            isDefault: false,
            source: "ios_ui",
            history: [
                AmberControl.SoulSnapshot(
                    id: "snap_cloud_1",
                    displayName: "云端旧史",
                    tagline: "",
                    soulMarkdown: "旧史",
                    updatedAtMs: 4_000,
                    source: "ios_ui"
                )
            ],
            userAddressing: "主公",
            avatarPresetId: "amber_crystal"
        )
        await coordinator.reconcile(remoteRevisionHint: 4)
        XCTAssertEqual(soulStore.soulMarkdown.count, longMarkdown.count)
        XCTAssertEqual(soulStore.userAddressing, "主公")
        XCTAssertEqual(soulStore.avatarPresetId, "amber_crystal")
        XCTAssertTrue(soulStore.rolePersonaBlock().contains("主公"))
        XCTAssertEqual(coordinator.syncedRevision, 4)

        // 2. Concurrent edit: cloud advances to rev 5 with an OLDER wall-clock updatedAtMs than Mac's edit!
        //    V1.1 must use baseRevision (4 != 5 -> 409), NOT updatedAtMs clock comparison.
        fakeSync.remote = AmberControl.SoulState(
            revision: 5,
            updatedAtMs: 5_100,
            displayName: "云端胜出版本",
            tagline: "iOS刚保存",
            soulMarkdown: "云端最新正文",
            isDefault: false,
            source: "ios_ui",
            history: [
                AmberControl.SoulSnapshot(
                    id: "snap_cloud_5",
                    displayName: "诸葛孔明",
                    tagline: "淡泊明志",
                    soulMarkdown: "prev",
                    updatedAtMs: 5_000,
                    source: "ios_ui",
                    userAddressing: "主公",
                    avatarPresetId: "amber_crystal"
                )
            ],
            userAddressing: "老板",
            avatarPresetId: "amber_crystal"
        )

        // Mac edits locally (local store revision bumps, updatedAtMs is much newer)
        _ = try soulStore.update(
            displayName: "Mac本机草稿",
            tagline: "Mac离线改的签名",
            soulMarkdown: "Mac本机离线正文",
            userAddressing: "老张"
        )
        XCTAssertTrue(coordinator.hasPendingLocalPush)
        XCTAssertEqual(coordinator.syncedRevision, 4, "syncedRevision must only hold server revision")

        await coordinator.reconcile(remoteRevisionHint: 5)
        XCTAssertEqual(fakeSync.putRequests.last?.baseRevision, 4)
        XCTAssertEqual(fakeSync.putRequests.last?.avatarPresetId, "amber_crystal", "macOS must pass through avatarPresetId without dropping it")
        XCTAssertEqual(fakeSync.putRequests.last?.userAddressing, "老张")

        // 409 adopted cloud rev 5 and preserved Mac draft in independent conflictBackup slot (not overwritten by remote history!)
        XCTAssertFalse(coordinator.hasPendingLocalPush)
        XCTAssertEqual(coordinator.syncedRevision, 5)
        XCTAssertEqual(soulStore.displayName, "云端胜出版本")
        XCTAssertEqual(soulStore.userAddressing, "老板")
        XCTAssertEqual(soulStore.history.first?.id, "snap_cloud_5")
        let backup = try XCTUnwrap(soulStore.conflictBackup)
        XCTAssertEqual(backup.displayName, "Mac本机草稿")
        XCTAssertEqual(backup.userAddressing, "老张")
        XCTAssertEqual(backup.avatarPresetId, "amber_crystal")

        // Backup survives restart from disk
        let reloadedStore = DesktopAgentSoulStore(directory: root)
        XCTAssertEqual(reloadedStore.conflictBackup?.displayName, "Mac本机草稿")

        // 3. One-click restore pushes conflictBackup with latest baseRevision = 5 -> succeeds as rev 6
        _ = try soulStore.restoreConflictBackup(source: "macos_ui")
        XCTAssertNil(soulStore.conflictBackup)
        XCTAssertTrue(coordinator.hasPendingLocalPush)
        await coordinator.reconcile(remoteRevisionHint: nil)
        XCTAssertEqual(fakeSync.putRequests.last?.baseRevision, 5)
        XCTAssertEqual(coordinator.syncedRevision, 6)
        XCTAssertEqual(soulStore.displayName, "Mac本机草稿")
        XCTAssertEqual(soulStore.avatarPresetId, "amber_crystal")
        XCTAssertFalse(coordinator.hasPendingLocalPush)

        // 4. 400 badRequest clears pendingPush to prevent infinite retry loop
        fakeSync.simulatedBadRequest = "invalid_soul_payload"
        _ = try soulStore.update(tagline: "触发400")
        XCTAssertTrue(coordinator.hasPendingLocalPush)
        await coordinator.reconcile(remoteRevisionHint: nil)
        XCTAssertFalse(coordinator.hasPendingLocalPush)
    }

    func testEditingOneFieldAndRestoringBackupPreserveOversizedRemoteText() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DesktopAgentSoulStore(directory: root)
        let text = String(repeating: "月", count: DesktopAgentSoulStore.maxMarkdownChars + 1)
        try store.applyRemote(.init(revision: 2, displayName: "Cloud", soulMarkdown: text, isDefault: false))
        _ = try store.update(displayName: store.displayName, tagline: "Changed", soulMarkdown: store.soulMarkdown)
        XCTAssertEqual(store.soulMarkdown, text)
        try store.saveConflictBackup(store.makeDraft())
        try store.applyRemote(.init(revision: 3))
        _ = try store.restoreConflictBackup()
        XCTAssertEqual(store.soulMarkdown, text)
        XCTAssertEqual(store.tagline, "Changed")
    }

    func testGETInFlightKeepsConcurrentEditAndLateBadRequestKeepsNewerDraft() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "soul-race-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DesktopAgentSoulStore(directory: root)
        let coordinator = DesktopCloudSoulCoordinator(soulStore: store, defaults: defaults)
        coordinator.debounceDuration = .seconds(60)
        let sync = FakeCloudSoulSync()
        sync.remote = .init(revision: 4, displayName: "Cloud", isDefault: false)
        coordinator.attach(gatewayId: "cloud", sync: sync)
        await coordinator.reconcile(remoteRevisionHint: 4)

        sync.remote.revision = 5
        sync.duringFetch = { _ = try store.update(displayName: "Draft during GET") }
        await coordinator.reconcile(remoteRevisionHint: 5)
        XCTAssertEqual(sync.putRequests.last?.baseRevision, 4)
        XCTAssertEqual(store.conflictBackup?.displayName, "Draft during GET")
        XCTAssertEqual(coordinator.syncedRevision, 5)

        _ = try store.update(displayName: "Rejected")
        sync.simulatedBadRequest = "invalid_soul_payload"
        sync.duringPut = { _ = try store.update(displayName: "Corrected") }
        await coordinator.reconcile(remoteRevisionHint: nil)
        XCTAssertTrue(coordinator.hasPendingLocalPush)
        XCTAssertEqual(store.displayName, "Corrected")
        sync.simulatedBadRequest = nil
        sync.duringPut = nil
        await coordinator.reconcile(remoteRevisionHint: nil)
        XCTAssertEqual(sync.remote.displayName, "Corrected")
        XCTAssertFalse(coordinator.hasPendingLocalPush)
    }

    func testRevokedResponseFromReplacedClientCannotUnpairNewClientOfSameGateway() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "soul-owner-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DesktopAgentSoulStore(directory: root)
        let coordinator = DesktopCloudSoulCoordinator(soulStore: store, defaults: defaults)
        let oldClient = FakeCloudSoulSync()
        let newClient = FakeCloudSoulSync()
        coordinator.attach(gatewayId: "cloud", sync: oldClient)
        var revoked = false
        coordinator.onUnauthorized = { revoked = true }
        oldClient.simulatedError = DesktopCloudError.unauthorized
        oldClient.duringFetch = { coordinator.attach(gatewayId: "cloud", sync: newClient) }
        await coordinator.reconcile(remoteRevisionHint: nil)
        XCTAssertFalse(revoked)
        XCTAssertNil(coordinator.lastSyncError)
    }

    func testSoulV11FirstAttachSeedAndForeignGatewayBackup() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "test.soulV11First.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let soulStore = DesktopAgentSoulStore(directory: root)
        _ = try soulStore.update(displayName: "本机自建人设", tagline: "离线创建", soulMarkdown: "本机正文", userAddressing: "大佬")

        let fakeSync = FakeCloudSoulSync()
        let coordinator = DesktopCloudSoulCoordinator(soulStore: soulStore, defaults: defaults)
        coordinator.debounceDuration = .seconds(60)
        coordinator.attach(gatewayId: "gw-seed", sync: fakeSync)

        // A rejected seed stays local until another edit; unchanged zero hints must stay quiet.
        fakeSync.simulatedBadRequest = "invalid_soul_payload"
        await coordinator.reconcile(remoteRevisionHint: 0)
        await coordinator.reconcile(remoteRevisionHint: 0)
        await coordinator.reconcile(remoteRevisionHint: nil)
        XCTAssertEqual(fakeSync.putRequests.count, 1)
        XCTAssertFalse(coordinator.hasPendingLocalPush)
        fakeSync.simulatedBadRequest = nil
        _ = try soulStore.update(tagline: "修订签名")

        // Cloud is rev 0 -> seeds with baseRevision = 0
        await coordinator.reconcile(remoteRevisionHint: 0)
        XCTAssertEqual(fakeSync.putRequests.count, 2)
        XCTAssertEqual(fakeSync.putRequests.first?.baseRevision, 0)
        XCTAssertEqual(coordinator.syncedRevision, 1)
        XCTAssertEqual(fakeSync.remote.displayName, "本机自建人设")
        XCTAssertEqual(fakeSync.remote.userAddressing, "大佬")

        // Detach gw-seed and attach fresh gw-other (rev 0) -> must NOT leak; puts old persona into conflictBackup
        coordinator.detach(clearPendingForGateway: "gw-seed")
        let freshSync = FakeCloudSoulSync()
        coordinator.attach(gatewayId: "gw-other", sync: freshSync)
        await coordinator.reconcile(remoteRevisionHint: 0)
        XCTAssertEqual(freshSync.putRequests.count, 0, "Foreign gateway persona must never leak to new rev-0 gateway")
        XCTAssertTrue(soulStore.isDefault)
        XCTAssertEqual(soulStore.conflictBackup?.displayName, "本机自建人设")
    }
}
