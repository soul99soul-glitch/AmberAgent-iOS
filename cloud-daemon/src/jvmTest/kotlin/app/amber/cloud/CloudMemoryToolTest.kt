package app.amber.cloud

import app.amber.ai.core.InputSchema
import app.amber.ai.ui.UIMessage
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.runtime.*
import app.amber.core.model.MemoryKind
import app.amber.core.model.MemoryScope
import java.nio.file.Files
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import kotlin.test.*

class CloudMemoryToolTest {
    private val dir = Files.createTempDirectory("amber-memory-tool").toFile()
    private val store = CloudMemoryStore(dir, clockMs = { 10_000L })

    @AfterTest fun clean() { dir.deleteRecursively() }

    private fun tool(json: String, agent: String = GLOBAL_MEMORY_AGENT_ID): JsonObject =
        CloudMemoryTool.execute(store, Json.parseToJsonElement(json).jsonObject, agent)

    private fun JsonObject.results() = getValue("results").jsonArray.map { it.jsonObject }
    private fun JsonObject.status() = getValue("status").jsonPrimitive.content
    private fun JsonObject.ok() = getValue("ok").jsonPrimitive.boolean

    @Test fun batchArchiveIsStableAcrossRetryReinforcementAndReload() {
        val ids = (1..30).map { n ->
            store.upsertMemory("偏好书单 $n", kind = MemoryKind.USER, sourceConversationId = "main", pinned = n == 1,
                expiresAt = when (n) { 1 -> 999L; 2 -> 20_000L; else -> null }).id
        }
        val items = ids.joinToString(",") { """{"id":$it}""" }
        val archive = """{"action":"archive","items":[$items]}"""
        val original = store.getSyncChanges(0).items
        val preview = tool("""{"action":"archive","dry_run":true,"items":[$items]}""")
        assertTrue(preview.results().all { it.status() == "would_apply" })
        assertEquals(30L, store.currentMemoryRev())
        val results = tool(archive).results()
        assertEquals(30, results.size)
        assertTrue(results.all { it.status() == "applied" && it["sync"] == JsonPrimitive("synced") })
        assertTrue(store.listMemories().isEmpty())
        assertTrue(store.recallForPrompt("偏好书单").isEmpty())
        assertEquals(30, tool("""{"action":"search","query":"书单","state":"archived","limit":50}""").results().size)
        assertTrue(tool("""{"action":"list"}""").results().isEmpty())
        assertTrue(tool(archive).results().all { it.status() == "unchanged" })
        assertTrue(store.upsertMemory("  偏好书单  1 ", scope = MemoryScope.CORE).archived)
        val reloaded = CloudMemoryStore(dir)
        assertEquals(60L, reloaded.currentMemoryRev())
        val archived = reloaded.getSyncChanges(30).items
        assertEquals(original.map { it.uid }, archived.map { it.uid })
        assertTrue(archived.all { it.archived && !it.deleted })
        val conflict = tool("""{"action":"unarchive","id":1,"revision":1}""")
        assertFalse(conflict.ok())
        assertEquals("conflict", conflict.results().single().status())
        assertEquals(60L, store.currentMemoryRev())
        assertTrue(tool("""{"action":"unarchive","items":[$items]}""").ok())
        val restored = store.getSyncChanges(60).items
        assertEquals(original.map { it.uid }, restored.map { it.uid })
        assertEquals(original.map { it.content }, restored.map { it.content })
        assertTrue(restored.first().pinned)
        assertNull(restored.first().expiresAt)
        assertEquals(20_000L, restored[1].expiresAt)
        assertTrue(store.listMemories().all { it.sourceConversationId == "main" && it.kind == MemoryKind.USER })
    }

    @Test fun invalidTargetsTombstonesAndOtherOwnersNeverModifyRows() {
        store.upsertMemory("主人记录")
        val bot = store.upsertMemory("专职记录", agentId = "bot:worker")
        val excess = (1..51).joinToString(",") { """{"id":$it}""" }
        for (args in listOf("", ""","items":[]""", ""","items":[$excess]""", ""","id":1,"items":[{"id":1}]""",
                ""","items":[{"id":1},{"id":1}]""", ""","id":2""", ""","id":1,"agentId":"bot:worker"""")) {
            assertFalse(tool("""{"action":"archive"$args}""").ok())
        }
        assertFalse(tool("""{"action":"pin","id":1}""", "bot:worker").ok())
        assertEquals(2L, store.currentMemoryRev())
        assertTrue(tool("""{"action":"delete","id":1}""").ok())
        assertFalse(tool("""{"action":"unarchive","id":1}""").ok())
        assertTrue(store.getSyncChanges(2).items.single().deleted)
        assertEquals(listOf(bot), store.listMemories(agentId = "bot:worker"))
    }

    @Test fun editTierPinAndMergeAreVersionedAndAtomic() {
        val a = store.upsertMemory("第一项")
        assertEquals(JsonPrimitive("unsupported"), tool("""{"action":"edit","id":1,"local_only":true}""")["error"])
        val b = store.upsertMemory("第二项")
        val conflict = tool("""{"action":"merge","items":[{"id":1},{"id":2,"revision":1}],"content":"合并"}""")
        assertEquals(listOf("skipped", "conflict"), conflict.results().map { it.status() })
        assertEquals(listOf(a, b), store.listMemories())
        assertTrue(tool("""{"action":"merge","items":[{"id":1},{"id":2}],"content":"合并"}""").ok())
        assertEquals(listOf(b.id), store.listMemories().single().supersedesIds)
        assertTrue(tool("""{"action":"pin","id":1}""").ok())
        assertTrue(store.listMemories().single().pinned)
        assertTrue(tool("""{"action":"unpin","id":1}""").ok())
        val edit = tool("""{"action":"edit","id":1,"scope":"core","confidence":0.6,"tags":["学习"]}""")
        assertTrue(edit.ok())
        val core = store.listMemories().single()
        assertEquals(MemoryScope.CORE, core.scope)
        assertFalse(core.pinned)
        assertEquals(0.6f, core.confidence)
        assertEquals(JsonPrimitive("学习"), tool("""{"action":"read","id":1}""").results().single()["tags"]!!.jsonArray.single())
        val local = tool("""{"action":"edit","id":1,"scope":"short_term"}""").results().single()
        assertEquals(JsonPrimitive("local_only"), local["sync"])
        assertTrue(store.getSyncChanges(0).items.none { !it.deleted && it.content == "合并" })
        assertTrue(tool("""{"action":"archive","id":1}""").ok())
        assertTrue(store.upsertMemory("合并", scope = MemoryScope.SHORT_TERM).archived)
        assertEquals(2, store.listMemories(true).size)
    }

    @Test fun mergePreservesLinksMetadataAndArchivedSourcesAcrossReload() {
        store.upsertMemory("初稿", pinned = true, tags = listOf("旧标签"), confidence = 0.5f, expiresAt = 15_000L)
        store.upsertMemory("来源一", tags = listOf("原标签"))
        store.upsertMemory("来源二")
        val original = store.getSyncChanges(0).items.associateBy { it.content }
        val merge = """{"action":"merge","items":[{"id":1},{"id":2}],"content":"合稿","kind":"project","tags":["新标签"],"expiresAt":20000,"confidence":0.75}"""
        assertTrue(tool(merge).ok())
        val rev = store.currentMemoryRev()
        assertTrue(tool(merge).results().all { it.status() == "unchanged" })
        assertEquals(rev, store.currentMemoryRev())
        assertTrue(tool("""{"action":"merge","items":[{"id":1},{"id":3}],"content":"定稿"}""").ok())
        store.upsertMemory("定稿")
        val reloaded = CloudMemoryStore(dir, clockMs = { 10_000L })
        val kept = reloaded.listMemories().single()
        assertEquals(listOf(2, 3), kept.supersedesIds)
        assertEquals(MemoryKind.PROJECT, kept.kind)
        assertEquals(20_000L, kept.expiresAt)
        assertEquals(0.75f, kept.confidence)
        assertTrue(kept.pinned)
        val all = reloaded.getSyncChanges(0).items
        assertEquals(original.getValue("初稿").uid, all.single { !it.archived }.uid)
        assertTrue(all.none { it.deleted })
        assertEquals(original.values.filter { it.content != "初稿" }.map { it.uid }.toSet(),
            all.filter { it.archived }.map { it.uid }.toSet())
        val primary = tool("""{"action":"read","id":1}""").results().single()
        assertEquals(Json.parseToJsonElement("[2,3]"), primary["supersedesIds"])
        assertEquals(JsonPrimitive("新标签"), primary["tags"]!!.jsonArray.single())
        val source = tool("""{"action":"read","id":2}""").results().single()
        assertEquals(JsonPrimitive("原标签"), source["tags"]!!.jsonArray.single())
        assertEquals(JsonPrimitive("来源一"), source["content"])
    }

    @Test fun registeredToolUsesOwnerScopeAndMasksSensitiveContent() = runBlocking {
        val kernel = CloudAgentKernel(dataDir = dir.resolve("kernel"), modelClient = CloudModelClient { _, _ -> UIMessage.assistant("ok") })
        try {
            val def = assertNotNull(kernel.toolRegistry.get("memory_tool"))
            assertTrue(def.ownerOnly)
            val schema = assertIs<InputSchema.Obj>(def.parameters)
            assertEquals(false, schema.additionalProperties)
            assertTrue("items" in schema.properties)
            val args = buildJsonObject { put("action", "list") }
            kernel.memoryStore.upsertMemory("API Key: fixture-value")
            assertFalse(kernel.toolRegistry.executeGate("memory_tool", args).jsonObject.ok())
            val reply = kernel.toolRegistry.executeGate("memory_tool", args, principal = CloudPrincipal.OwnerUser("owner", "app"))
            assertTrue(reply.jsonObject.ok())
            assertFalse("fixture-value" in reply.toString())
        } finally {
            kernel.orchestrationStore.close()
        }
    }
}
