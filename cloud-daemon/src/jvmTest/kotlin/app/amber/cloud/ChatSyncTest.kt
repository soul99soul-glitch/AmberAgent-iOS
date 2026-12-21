package app.amber.cloud

import app.amber.cloud.gateway.*
import app.amber.cloud.runtime.*
import io.ktor.client.request.*
import io.ktor.client.statement.*
import io.ktor.server.testing.testApplication
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import kotlin.test.*

class ChatSyncTest {
    @Test fun legacyUnnamedDeviceCannotBeClaimedByCloud() {
        val dir = Files.createTempDirectory("memory-ownership").toFile()
        try {
            val store = CloudMemoryStore(dir)
            store.applySyncBatch(listOf(MemoryBatchOpDto("op", "old", op = "upsert",
                record = SyncMemoryDto("old", scope = "long_term", kind = "note", content = "相同内容"))), "phone")
            store.upsertMemory("相同内容", pinned = true)
            val rows = store.getSyncChanges(0).items
            assertEquals(2, rows.size)
            assertFalse(rows.single { it.originDeviceId == "phone" }.pinned)
            assertEquals("云端", rows.single { it.originDeviceId == "cloud" }.originDeviceName)
        } finally { dir.deleteRecursively() }
    }

    @Test fun namedOriginsAndBotScopesDoNotCollapse() {
        val dir = Files.createTempDirectory("memory-agents").toFile()
        try {
            val store = CloudMemoryStore(dir)
            fun write(uid: String, source: String, agent: String = "global") = store.applySyncBatch(listOf(
                MemoryBatchOpDto(uid, uid, op = "upsert", record = SyncMemoryDto(uid, scope = "core", kind = "user",
                    content = "同一事实", originDeviceName = source, agentId = agent))
            ), source).results.single()
            assertEquals("applied", write("a", "iPhone").status)
            assertEquals("duplicate", write("b", "iPhone").status)
            assertEquals("applied", write("c", "Mac").status)
            val unnamed = MemoryBatchOpDto("e", "e", op = "upsert",
                record = SyncMemoryDto("e", scope = "core", kind = "user", content = "同一事实"))
            assertEquals("applied", store.applySyncBatch(listOf(unnamed), "tablet", "iPad").results.single().status)
            val pinned = unnamed.copy(uid = "f", record = unnamed.record!!.copy(uid = "f", pinned = true))
            val merged = store.applySyncBatch(listOf(pinned), "tablet", "iPad")
            assertEquals("duplicate", merged.results.single().status)
            assertTrue(merged.revisionChanged)
            assertFalse(store.applySyncBatch(listOf(pinned), "tablet", "iPad").revisionChanged)
            assertEquals("applied", write("d", "Mac", "bot:one").status)
            assertEquals(1, store.recallForPrompt("", agentId = "bot:one").size)
            assertEquals("rejected", write("d", "Mac", "global").status)
            store.applySyncBatch(listOf(MemoryBatchOpDto("rm", "d", op = "delete")), "Mac")
            val page = store.getSyncChanges(0)
            assertEquals(4, page.items.size)
            assertTrue(page.items.single { it.agentId == "bot:one" }.deleted)
        } finally { dir.deleteRecursively() }
    }

    @Test fun authenticatedRoundTripAndWakeups() = testApplication {
        val dir = Files.createTempDirectory("chat-sync").toFile()
        val state = CloudGatewayState(dir)
        try {
            application { configureCloudGateway(state, memoryStore = CloudMemoryStore(dir)) }
            fun pair(name: String) = (state.pairDevice(state.issuePairingTicket(), "ios", name) as CloudGatewayState.PairResult.Success).token
            val token = pair("iPhone")
            pair("iPad")
            val phone = state.loadDevicesStrict().first { it.name == "iPhone" }
            val tablet = state.loadDevicesStrict().first { it.name == "iPad" }
            val path = "/v2/sync/messages"
            assertEquals(401, client.get(path).status.value)
            assertEquals(400, client.get("$path?limit=201") { bearerAuth(token) }.status.value)
            assertEquals(400, client.get("$path?afterSeq=-1") { bearerAuth(token) }.status.value)
            val sample = """{"clientMessageId":"s","conversationKey":"primary","role":"user","text":"字","createdAtMs":1}"""
            assertEquals(400, client.post(path) {
                bearerAuth(token)
                setBody("""{"messages":[${List(51) { sample }.joinToString(",")}]}""")
            }.status.value)
            assertEquals(413, client.post(path) {
                bearerAuth(token)
                setBody("""{"messages":[${sample.replace("字", "字".repeat(90000))}]}""")
            }.status.value)
            val body = """{"messages":[{"clientMessageId":"a","conversationKey":"primary","role":"user","text":"sk-123456789012345","createdAtMs":10,"originDeviceId":"forged"},
                {"clientMessageId":"b","conversationKey":"bot:x","botId":"x","role":"assistant","text":"ok","createdAtMs":20},
                {"clientMessageId":"c","conversationKey":"primary","role":"tool","text":"private","createdAtMs":25}]}"""
            suspend fun push() = gatewayJson.decodeFromString<ChatReceipt>(client.post(path) { bearerAuth(token); setBody(body) }.bodyAsText())
            assertEquals(2, push().accepted)
            assertEquals(2, push().deduplicated)
            val first = gatewayJson.decodeFromString<ChatPage>(client.get("$path?limit=1") { bearerAuth(token) }.bodyAsText())
            assertEquals(phone.id, first.items.single().originDeviceId)
            assertFalse(first.items.single().text.contains("sk-"))
            assertTrue(first.hasMore)
            assertEquals("x", state.chatSyncStore.page(first.nextSeq, 1).items.single().botId)
            assertEquals("rw-------", PosixFilePermissions.toString(Files.getPosixFilePermissions(dir.resolve("chat-sync.db").toPath())))
            client.post("/v2/memory/batch") {
                bearerAuth(token)
                setBody("""{"ops":[{"opId":"1","uid":"u","op":"upsert","record":{"uid":"u","agentId":"bot:x","scope":"core","kind":"user","content":"green"}}]}""")
            }
            val memory = CloudMemoryStore(dir).getSyncChanges(0).items.single()
            assertEquals("bot:x", memory.agentId)
            assertEquals("iPhone", memory.originDeviceName)
            val replay = state.chatSyncStore.page(999, 1)
            assertEquals(1L, replay.nextSeq)
            assertTrue(replay.hasMore)
            assertEquals("invalid_created_at", ChatSyncMessageUploadDto("bad", "primary",
                role = "user", text = "x", createdAtMs = 0).rejection())
            for (name in listOf("chat-sync.db-wal", "chat-sync.db-shm")) {
                assertEquals("rw-------", PosixFilePermissions.toString(Files.getPosixFilePermissions(dir.resolve(name).toPath())))
            }
            val types = listOf("chat.sync", "chat.sync", "memory.sync")
            for (device in listOf(phone, tablet)) {
                val expected = if (device == phone) emptyList() else types
                val events = state.eventBus.replayAfter(device, 0) as EventReplayResult.Events
                assertEquals(expected, events.events.map { it.envelope.type }.filter { it in types })
                assertEquals(expected, state.deviceEventBus.pollEvents(device, waitSeconds = 0).events.map { it.type }.filter { it in types })
            }
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }
}
