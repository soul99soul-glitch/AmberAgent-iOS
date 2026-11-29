package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.StatusResponseDto
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.MemoryBatchOpDto
import app.amber.cloud.runtime.MemoryBatchRequestDto
import app.amber.cloud.runtime.MemoryBatchResponseDto
import app.amber.cloud.runtime.MemoryChangesResponseDto
import app.amber.cloud.runtime.SyncMemoryDto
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
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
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

            clock.set(20_000L)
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
            assertEquals(2L, dup.memoryRev)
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

            // Advance clock past 90 days -> tombstone is pruned, tombstoneWatermarkRev advances to 3
            clock.addAndGet(CloudMemoryStore.TOMBSTONE_RETENTION_MS + 1_000L)
            val staleCursor = store.getSyncChanges(since = 1L, limit = 50)
            assertTrue(staleCursor.resetRequired)
            assertTrue(staleCursor.items.isEmpty())

            // Full reset from since=0 must NOT loop on resetRequired and must return remaining live items
            val fullReset = store.getSyncChanges(since = 0L, limit = 50)
            assertFalse(fullReset.resetRequired)
            assertEquals(listOf("uid-stay"), fullReset.items.map { it.uid })
            assertEquals(3L, fullReset.nextRev)

            val currentCursor = store.getSyncChanges(since = 3L, limit = 50)
            assertFalse(currentCursor.resetRequired)
            assertEquals(3L, currentCursor.nextRev)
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
