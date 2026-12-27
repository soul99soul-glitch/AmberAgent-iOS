package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.StatusResponseDto
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.OrchestrationHash
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.CloudToolRegistry
import app.amber.cloud.runtime.ExecutionScope
import app.amber.cloud.runtime.MemoryBatchOpDto
import app.amber.cloud.runtime.MemoryBatchRequestDto
import app.amber.cloud.runtime.MemoryBatchResponseDto
import app.amber.cloud.runtime.MemoryChangesResponseDto
import app.amber.cloud.runtime.SyncMemoryDto
import app.amber.cloud.tasks.TaskCallContext
import app.amber.core.memory.model.MemoryRecord
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MemoryKind
import app.amber.core.model.MemoryScope
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class MemorySyncTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    @Test
    fun expiredPinnedCoreIsExcludedOnlyFromActiveQueries() {
        val dir = Files.createTempDirectory("memory-expiry").toFile()
        try {
            var now = 999L
            val store = CloudMemoryStore(dir, clockMs = { now })
            store.applySyncBatch(listOf(MemoryBatchOpDto(
                "op-expiry", "core-1", op = "upsert",
                record = SyncMemoryDto("core-1", scope = "core", kind = "user", content = "曾经喜欢红茶",
                    pinned = true, expiresAt = 1000L, createdAtMs = 500L, updatedAtMs = 500L),
            )), originDeviceId = "phone")
            store.upsertMemory("现在喜欢绿茶")
            assertEquals(2, store.listMemories().size)
            now = 1000L
            assertEquals("现在喜欢绿茶", store.listMemories().single().content)
            assertEquals("现在喜欢绿茶", store.recallForPrompt("绿茶", stableCoreForPrompt = true).single().content)
            assertEquals(2, store.listMemories(includeArchived = true).size)
            assertEquals(1000L, store.getSyncChanges(0).items.single { it.uid == "core-1" }.expiresAt)
        } finally { dir.deleteRecursively() }
    }

    private fun pairOwnerDevice(state: CloudGatewayState, name: String = "iPhone"): String {
        val secret = state.issuePairingTicket()
        val paired = state.pairDevice(secret = secret, platform = "ios", deviceName = name)
        return (paired as CloudGatewayState.PairResult.Success).token
    }

    @Test
    fun legacy_json_migration_backfills_uid_rev_and_enforces_0600_permissions() {
        val dir = Files.createTempDirectory("mem-sync-legacy").toFile()
        try {
            val legacyRecord = MemoryRecord(
                id = 1,
                content = "喜欢手冲咖啡",
                scope = MemoryScope.LONG_TERM,
                kind = MemoryKind.USER,
                assistantId = DEFAULT_ASSISTANT_ID.toString(),
                createdAt = 1_000L,
                updatedAt = 2_000L,
            )
            File(dir, "memories.json").writeText(json.encodeToString(listOf(legacyRecord)))

            val store = CloudMemoryStore(dir)
            val changes = store.getSyncChanges(since = 0L, limit = 50)
            assertEquals(1, changes.items.size)
            val migrated = changes.items.single()
            assertTrue(migrated.uid.isNotBlank())
            assertEquals(1L, migrated.rev)
            assertEquals("喜欢手冲咖啡", migrated.content)
            assertEquals(1L, store.currentMemoryRev())

            // Reload preserves exact uid & rev without re-allocating.
            val reloaded = CloudMemoryStore(dir)
            val afterReload = reloaded.getSyncChanges(since = 0L, limit = 50)
            assertEquals(migrated.uid, afterReload.items.single().uid)
            assertEquals(migrated.rev, afterReload.items.single().rev)

            // File permissions on agent-memories.json must be 0600 (rw-------).
            val scopedFile = File(dir, "agent-memories.json").toPath()
            assertTrue(Files.exists(scopedFile))
            val perms = PosixFilePermissions.toString(Files.getPosixFilePermissions(scopedFile))
            assertEquals("rw-------", perms)
            assertEquals("rw-------", PosixFilePermissions.toString(Files.getPosixFilePermissions(dir.resolve("memories.json").toPath())))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun batch_dedup_merges_pinned_and_confidence_and_returns_canonical_uid() {
        val dir = Files.createTempDirectory("mem-sync-dedup").toFile()
        try {
            val clock = AtomicLong(10_000L)
            val store = CloudMemoryStore(dir, clockMs = { clock.get() })
            val first = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "op-1",
                        uid = "uid-iphone-1",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-iphone-1",
                            scope = "long_term",
                            kind = "user",
                            content = "  喜欢   无糖拿铁 ",
                            pinned = false,
                            confidence = 0.6,
                            createdAtMs = 1_000L,
                            updatedAtMs = 1_000L,
                        ),
                    )
                ),
                originDeviceId = "dev-iphone",
            )
            assertEquals("applied", first.results.single().status)
            assertEquals(1L, first.memoryRev)

            assertEquals(first.results.single().current, store.getSyncChanges(0).items.single())
            clock.set(20_000L)
            store.upsertMemory("喜欢 无糖拿铁", kind = MemoryKind.USER)
            // Missing device labels on old records must not make them cloud-owned.
            val split = store.getSyncChanges(0).items
            assertEquals(2, split.size)
            assertEquals(first.results.single().current, split.single { it.originDeviceId == "dev-iphone" })
            val cloud = split.single { it.originDeviceId == "cloud" }
            assertEquals("云端", cloud.originDeviceName)
            assertEquals(2L, cloud.rev)
            val dup = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "op-2",
                        uid = "uid-mac-9",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-mac-9",
                            scope = "long_term",
                            kind = "user",
                            content = "喜欢 无糖拿铁",
                            pinned = true,
                            confidence = 0.95,
                            createdAtMs = 2_000L,
                            updatedAtMs = 2_000L,
                        ),
                    )
                ),
                originDeviceId = "dev-mac",
            )
            val dupRes = dup.results.single()
            assertEquals("duplicate", dupRes.status)
            assertEquals("uid-iphone-1", dupRes.canonicalUid)
            assertEquals(true, dupRes.current?.pinned)
            assertEquals(0.95, dupRes.current?.confidence ?: 0.0, 0.001)
            assertEquals(3L, dup.memoryRev)
            assertEquals(2, store.listMemories().size)
            assertEquals(cloud, store.getSyncChanges(0).items.single { it.uid == cloud.uid })
            val canonical = requireNotNull(dupRes.current)
            val archive = MemoryBatchOpDto("archive", canonical.uid, canonical.rev, "upsert", canonical.copy(archived = true))
            val archivedDevice = requireNotNull(store.applySyncBatch(listOf(archive), "dev-mac").results.single().current)
            assertTrue(archivedDevice.archived)
            assertEquals(canonical.uid, archivedDevice.uid)
            assertEquals(1, store.listMemories().size)
            val archiveCloud = MemoryBatchOpDto("archive-cloud", cloud.uid, cloud.rev, "upsert", cloud.copy(archived = true))
            val archivedCloud = requireNotNull(store.applySyncBatch(listOf(archiveCloud), "cloud").results.single().current)
            assertTrue(store.listMemories().isEmpty())
            assertTrue(store.upsertMemory("喜欢 无糖拿铁", kind = MemoryKind.USER).archived)
            val after = store.getSyncChanges(0).items
            assertEquals(2, after.size)
            assertEquals(archivedDevice, after.single { it.uid == canonical.uid })
            assertEquals(archivedCloud, after.single { it.uid == cloud.uid })
            assertTrue(after.all { it.archived })
            assertEquals(archivedCloud.rev, store.currentMemoryRev())
            assertEquals(2, store.listMemories(includeArchived = true).size)
            // Reactivating the device's canonical UID also leaves the cloud copy untouched.
            val restore = MemoryBatchOpDto("restore", canonical.uid, archivedDevice.rev, "upsert", canonical)
            val restored = requireNotNull(store.applySyncBatch(listOf(restore), "dev-mac").results.single().current)
            assertEquals(canonical.uid, restored.uid)
            assertFalse(restored.archived)
            assertEquals(archivedCloud, store.getSyncChanges(0).items.single { it.uid == cloud.uid })
            assertEquals(1, store.listMemories().size)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun batch_idempotent_unchanged_and_lww_and_delete_wins_conflicts() {
        val dir = Files.createTempDirectory("mem-sync-conflict").toFile()
        try {
            val clock = AtomicLong(100_000L)
            val store = CloudMemoryStore(dir, clockMs = { clock.get() })

            // Create initial record (rev 1, updatedAtMs = 5_000)
            val init = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "create",
                        uid = "uid-1",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-1",
                            scope = "core",
                            kind = "user",
                            content = "偏好简洁回答",
                            createdAtMs = 5_000L,
                            updatedAtMs = 5_000L,
                        ),
                    )
                ),
                originDeviceId = "dev-a",
            )
            assertEquals(1L, init.memoryRev)

            // Same baseRev + identical content -> unchanged, no rev bump
            val unchanged = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "noop",
                        uid = "uid-1",
                        baseRev = 1L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-1",
                            scope = "core",
                            kind = "user",
                            content = "偏好简洁回答",
                            createdAtMs = 5_000L,
                            updatedAtMs = 6_000L,
                        ),
                    )
                ),
                originDeviceId = "dev-a",
            )
            assertEquals("unchanged", unchanged.results.single().status)
            assertEquals(1L, unchanged.memoryRev)

            // Advance cloud to rev 2 with updatedAtMs = 10_000
            val applied = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "edit-a",
                        uid = "uid-1",
                        baseRev = 1L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-1",
                            scope = "core",
                            kind = "user",
                            content = "偏好极简中文回答",
                            createdAtMs = 5_000L,
                            updatedAtMs = 10_000L,
                        ),
                    )
                ),
                originDeviceId = "dev-a",
            )
            assertEquals("applied", applied.results.single().status)
            assertEquals(2L, applied.memoryRev)

            // Stale baseRev=1 with equal updatedAtMs=10_000 -> tie keeps cloud -> conflict + current
            val tieConflict = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "tie-b",
                        uid = "uid-1",
                        baseRev = 1L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-1",
                            scope = "core",
                            kind = "user",
                            content = "并发同时间修改",
                            createdAtMs = 5_000L,
                            updatedAtMs = 10_000L,
                        ),
                    )
                ),
                originDeviceId = "dev-b",
            )
            assertEquals("conflict", tieConflict.results.single().status)
            assertEquals("偏好极简中文回答", tieConflict.results.single().current?.content)
            assertEquals(2L, tieConflict.memoryRev)

            // Stale baseRev=1 with strictly newer updatedAtMs=12_000 -> LWW wins -> applied (rev 3)
            val lwwWin = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "lww-b",
                        uid = "uid-1",
                        baseRev = 1L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-1",
                            scope = "core",
                            kind = "user",
                            content = "较新的端侧更新",
                            createdAtMs = 5_000L,
                            updatedAtMs = 12_000L,
                        ),
                    )
                ),
                originDeviceId = "dev-b",
            )
            assertEquals("applied", lwwWin.results.single().status)
            assertEquals(3L, lwwWin.memoryRev)

            // Concurrent delete with stale baseRev=1 -> delete wins -> applied (rev 4)
            val deleteWins = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "del-a",
                        uid = "uid-1",
                        baseRev = 1L,
                        op = "delete",
                    )
                ),
                originDeviceId = "dev-a",
            )
            assertEquals("applied", deleteWins.results.single().status)
            assertEquals(4L, deleteWins.memoryRev)
            assertTrue(store.listMemories().isEmpty())
            assertFalse(dir.resolve("agent-memories.json").readText().contains("较新的端侧更新"))

            // Later upsert with huge updatedAtMs against deleted record -> delete still wins -> conflict(deleted=true)
            val resurrectAttempt = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "resurrect",
                        uid = "uid-1",
                        baseRev = 3L,
                        op = "upsert",
                        record = SyncMemoryDto(
                            uid = "uid-1",
                            scope = "core",
                            kind = "user",
                            content = "试图复活已删除记忆",
                            updatedAtMs = 999_999L,
                        ),
                    )
                ),
                originDeviceId = "dev-b",
            )
            assertEquals("conflict", resurrectAttempt.results.single().status)
            assertEquals(true, resurrectAttempt.results.single().current?.deleted)
            assertEquals(4L, resurrectAttempt.memoryRev)

            // Deleting an already-deleted record is an idempotent no-op
            val repeatDelete = store.applySyncBatch(
                ops = listOf(MemoryBatchOpDto(opId = "del-2", uid = "uid-1", baseRev = 4L, op = "delete")),
                originDeviceId = "dev-b",
            )
            assertEquals("unchanged", repeatDelete.results.single().status)
            assertEquals(4L, repeatDelete.memoryRev)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun tombstone_pruning_after_90_days_triggers_reset_required() {
        val dir = Files.createTempDirectory("mem-sync-tombstone").toFile()
        try {
            val clock = AtomicLong(1_000_000L)
            val store = CloudMemoryStore(dir, clockMs = { clock.get() })

            store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "c1",
                        uid = "uid-gone",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-gone", scope = "long_term", kind = "note", content = "待删", updatedAtMs = clock.get()),
                    ),
                    MemoryBatchOpDto(
                        opId = "c2",
                        uid = "uid-stay",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-stay", scope = "long_term", kind = "note", content = "保留", updatedAtMs = clock.get()),
                    ),
                    MemoryBatchOpDto(
                        opId = "c3",
                        uid = "uid-stay-too",
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-stay-too", scope = "long_term", kind = "note", content = "保留第二页", updatedAtMs = clock.get()),
                    ),
                ),
                originDeviceId = "dev-a",
            )
            store.applySyncBatch(
                ops = listOf(MemoryBatchOpDto(opId = "d1", uid = "uid-gone", baseRev = 1L, op = "delete")),
                originDeviceId = "dev-a",
            )

            // Within 90 days: tombstone is returned and resetRequired == false
            val beforeExpiry = store.getSyncChanges(since = 0L, limit = 50)
            assertFalse(beforeExpiry.resetRequired)
            assertTrue(beforeExpiry.items.any { it.uid == "uid-gone" && it.deleted })

            // Both surviving records precede the pruned tombstone's revision.
            clock.addAndGet(CloudMemoryStore.TOMBSTONE_RETENTION_MS + 1_000L)
            val staleCursor = store.getSyncChanges(since = 1L, limit = 50)
            assertTrue(staleCursor.resetRequired)
            assertTrue(staleCursor.items.isEmpty())

            // Full reset from since=0 must NOT loop on resetRequired and must return remaining live items
            val first = store.getSyncChanges(since = 0L, limit = 1)
            assertFalse(first.resetRequired)
            assertTrue(first.hasMore)
            val next = CloudMemoryStore(dir, clockMs = clock::get).getSyncChanges(since = first.nextRev, limit = 1)
            assertFalse(next.resetRequired)
            assertFalse(next.hasMore)
            assertEquals(setOf("uid-stay", "uid-stay-too"), (first.items + next.items).map { it.uid }.toSet())
            val currentCursor = store.getSyncChanges(since = next.nextRev, limit = 50)
            assertFalse(currentCursor.resetRequired)
            assertTrue(currentCursor.items.isEmpty())
            assertEquals(store.currentMemoryRev(), currentCursor.nextRev)
            // An offline device may edit an unchanged survivor with a slow clock. Compaction
            // must retain its original valid base until a real content edit supersedes it.
            val oldBase = beforeExpiry.items.single { it.uid == "uid-stay" }
            val offlineEdit = MemoryBatchOpDto("offline", oldBase.uid, oldBase.rev, "upsert",
                oldBase.copy(content = "离线编辑", updatedAtMs = 1))
            assertEquals("applied", store.applySyncBatch(listOf(offlineEdit), "mac").results.single().status)
            val staleEdit = offlineEdit.copy(record = oldBase.copy(content = "旧编辑", updatedAtMs = 1))
            assertEquals("conflict", store.applySyncBatch(listOf(staleEdit), "ipad").results.single().status)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun rejects_placeholders_out_of_scope_and_isolates_non_global_agent_memories() {
        val dir = Files.createTempDirectory("mem-sync-reject").toFile()
        try {
            val store = CloudMemoryStore(dir)
            // Non-global memory must NOT bump memoryRev or appear in sync changes (I6).
            store.upsertMemory("Hub 隔离秘密", scope = MemoryScope.LONG_TERM, kind = MemoryKind.PROJECT, agentId = "coding")
            assertEquals(0L, store.currentMemoryRev())
            assertTrue(store.getSyncChanges(since = 0L, limit = 50).items.isEmpty())

            val resp = store.applySyncBatch(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "r1",
                        uid = "uid-placeholder",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-placeholder", scope = "long_term", kind = "note", content = "key=<redacted>"),
                    ),
                    MemoryBatchOpDto(
                        opId = "r2",
                        uid = "uid-short",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-short", scope = "short_term", kind = "note", content = "短期噪声"),
                    ),
                    MemoryBatchOpDto(
                        opId = "r3",
                        uid = "uid-topic",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-topic", scope = "long_term", kind = "topic", content = "主题聚合"),
                    ),
                    MemoryBatchOpDto(
                        opId = "r4",
                        uid = "uid-too-long",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-too-long", scope = "long_term", kind = "note", content = "a".repeat(CloudMemoryStore.MAX_SYNC_CONTENT_LENGTH + 1)),
                    ),
                ),
                originDeviceId = "dev-a",
            )
            assertEquals(listOf("rejected", "rejected", "rejected", "rejected"), resp.results.map { it.status })
            assertEquals("placeholder_credential_rejected", resp.results[0].reason)
            assertEquals("unsupported_scope", resp.results[1].reason)
            assertEquals("unsupported_kind", resp.results[2].reason)
            assertEquals("content_too_long", resp.results[3].reason)
            assertEquals(0L, resp.memoryRev)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun private_cloud_memories_and_hub_promotions_have_no_live_global_identity() {
        val dir = Files.createTempDirectory("mem-sync-scope").toFile()
        try {
            val store = CloudMemoryStore(dir)
            store.upsertMemory("我的密码是 测试示例")
            assertEquals(0L, store.currentMemoryRev())
            val incoming = SyncMemoryDto("private", scope = "long_term", kind = "note", content = "身份证信息示例")
            val rejected = store.applySyncBatch(listOf(MemoryBatchOpDto("private", incoming.uid, op = "upsert", record = incoming)), "iphone")
            assertEquals("sensitive_content", rejected.results.single().reason)
            assertFalse(dir.resolve("agent-memories.json").readText().contains(incoming.content))

            val moved = store.upsertMemory("项目联系人", sourceConversationId = "conversation-1")
            val published = store.getSyncChanges(0).items.single()
            store.moveConversationMemories(setOf("conversation-1"), GLOBAL_MEMORY_AGENT_ID, "project-hub")
            val withdrawal = store.getSyncChanges(published.rev).items.single()
            assertEquals(published.uid, withdrawal.uid)
            assertTrue(withdrawal.deleted)
            assertEquals("", withdrawal.content)
            assertEquals(moved.id, store.listMemories(agentId = "project-hub").single().id)
            val stale = MemoryBatchOpDto("stale", published.uid, published.rev, "upsert", published.copy(content = "来自旧设备"))
            assertTrue(store.applySyncBatch(listOf(stale), "iphone").results.single().current!!.deleted)
            store.moveConversationMemories(setOf("conversation-1"), GLOBAL_MEMORY_AGENT_ID, "project-hub")
            assertEquals(withdrawal.rev, store.currentMemoryRev())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun preexisting_published_sensitive_memory_is_withdrawn_on_upgrade() {
        val dir = Files.createTempDirectory("mem-sync-upgrade").toFile()
        try {
            val initial = CloudMemoryStore(dir)
            initial.upsertMemory("旧版测试记录")
            val published = initial.getSyncChanges(0).items.single()
            val file = dir.resolve("agent-memories.json")
            file.writeText(file.readText().replace("\"schemaVersion\": 3", "\"schemaVersion\": 2")
                .replace("旧版测试记录", "我的密码是 测试示例"))
            val upgraded = CloudMemoryStore(dir)
            val withdrawal = upgraded.getSyncChanges(published.rev).items.single()
            assertTrue(withdrawal.deleted)
            assertEquals(published.uid, withdrawal.uid)
            assertEquals("", withdrawal.content)
            assertEquals("我的密码是 测试示例", upgraded.listMemories().single().content)
            assertEquals(withdrawal.rev, CloudMemoryStore(dir).currentMemoryRev())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun approved_worker_memory_uses_authenticated_task_agent_instead_of_global_memory() = runBlocking {
        val dir = Files.createTempDirectory("mem-sync-worker").toFile()
        val kernel = CloudAgentKernel(dataDir = dir, modelClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") })
        try {
            val args = buildJsonObject { put("content", "项目专用记录"); put("agentId", GLOBAL_MEMORY_AGENT_ID) }
            val context = TaskCallContext("work", "project-hub", "session", setOf("memory_write"))
            val grant = CloudToolRegistry.ApprovalGrant("work", "call", "memory_write", OrchestrationHash.sha256Hex(args.toString())) { true }
            val worker = kernel.toolRegistry.executeGate("memory_write", args, ExecutionScope.SUBAGENT, context, approvalGrant = grant)
            assertEquals("true", worker.jsonObject["ok"]?.jsonPrimitive?.content)
            assertEquals("项目专用记录", kernel.memoryStore.listMemories(agentId = context.agentId).single().content)
            assertTrue(kernel.memoryStore.getSyncChanges(0).items.isEmpty())
            kernel.toolRegistry.executeGate("memory_write", buildJsonObject { put("content", "主对话记录") })
            assertEquals("主对话记录", kernel.memoryStore.getSyncChanges(0).items.single().content)
        } finally {
            kernel.orchestrationStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun http_routes_expose_memory_sync_and_hints_on_status_and_dialogue_events() = testApplication {
        val dir = Files.createTempDirectory("mem-sync-http").toFile()
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") },
        )
        try {
            application {
                configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel))
            }

            // Unauthenticated calls rejected with 401
            assertEquals(401, client.get("/v2/memory/changes?since=0&limit=10").status.value)
            assertEquals(401, client.post("/v2/memory/batch") { setBody("""{"ops":[]}""") }.status.value)

            val token = pairOwnerDevice(kernel.gatewayState)

            // Push 2 items via POST /v2/memory/batch
            val batchReq = MemoryBatchRequestDto(
                ops = listOf(
                    MemoryBatchOpDto(
                        opId = "b1",
                        uid = "uid-http-1",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-http-1", scope = "core", kind = "user", content = "常住上海", updatedAtMs = 10_000L),
                    ),
                    MemoryBatchOpDto(
                        opId = "b2",
                        uid = "uid-http-2",
                        baseRev = 0L,
                        op = "upsert",
                        record = SyncMemoryDto(uid = "uid-http-2", scope = "long_term", kind = "project", content = "正在推进端云融合 P2a", updatedAtMs = 11_000L),
                    ),
                )
            )
            val batchResp = client.post("/v2/memory/batch") {
                bearerAuth(token)
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(batchReq))
            }
            assertEquals(200, batchResp.status.value)
            val decodedBatch = json.decodeFromString<MemoryBatchResponseDto>(batchResp.bodyAsText())
            assertEquals(2L, decodedBatch.memoryRev)
            assertEquals(listOf("applied", "applied"), decodedBatch.results.map { it.status })

            // Paginated GET /v2/memory/changes
            val page1 = json.decodeFromString<MemoryChangesResponseDto>(
                client.get("/v2/memory/changes?since=0&limit=1") { bearerAuth(token) }.bodyAsText()
            )
            assertEquals(1, page1.items.size)
            assertTrue(page1.hasMore)
            assertEquals(1L, page1.nextRev)

            val page2 = json.decodeFromString<MemoryChangesResponseDto>(
                client.get("/v2/memory/changes?since=${page1.nextRev}&limit=1") { bearerAuth(token) }.bodyAsText()
            )
            assertEquals(1, page2.items.size)
            assertFalse(page2.hasMore)
            assertEquals(2L, page2.nextRev)

            // Batch limits enforced (>50 ops)
            val tooMany = MemoryBatchRequestDto(ops = (1..51).map {
                MemoryBatchOpDto(opId = "x$it", uid = "u$it", baseRev = 0L, op = "delete")
            })
            val tooManyResp = client.post("/v2/memory/batch") {
                bearerAuth(token)
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(tooMany))
            }
            assertEquals(400, tooManyResp.status.value)
            val tooLarge = client.post("/v2/memory/batch") {
                bearerAuth(token)
                contentType(ContentType.Application.Json)
                setBody(" ".repeat(CloudMemoryStore.MAX_BATCH_BYTES + 1))
            }
            assertEquals(400, tooLarge.status.value)
            assertTrue(tooLarge.bodyAsText().contains("batch_too_large"))

            // Hints on GET /v1/status and GET /v2/dialogue/events
            val statusDto = json.decodeFromString<StatusResponseDto>(
                client.get("/v1/status") { bearerAuth(token) }.bodyAsText()
            )
            assertEquals(2L, statusDto.memoryRev)

            val dialogueBody = client.get("/v2/dialogue/events?after=0&limit=20") { bearerAuth(token) }.bodyAsText()
            val dialogueObj = json.parseToJsonElement(dialogueBody).jsonObject
            assertEquals(2L, dialogueObj["memoryRev"]?.jsonPrimitive?.long)
            assertNotNull(dialogueObj["items"])
        } finally {
            kernel.orchestrationStore.close()
            dir.deleteRecursively()
        }
    }
}
