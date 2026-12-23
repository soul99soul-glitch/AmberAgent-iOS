package app.amber.cloud

import app.amber.ai.core.TokenUsage
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.MemoryBatchOpDto
import app.amber.cloud.runtime.SyncMemoryDto
import app.amber.cloud.runtime.tidyMemoriesIfDue
import app.amber.core.model.MemoryScope
import kotlinx.coroutines.runBlocking
import java.io.File
import java.nio.file.Files
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class CloudMemoryTidyTest {
    private val day = 86_400_000L
    private var now = Instant.parse("2026-12-22T18:00:00Z").toEpochMilli()
    private val requests = mutableListOf<String>()
    private var respond: () -> String = { "{}" }
    private fun open(dir: File): CloudAgentKernel {
        val model = object : CloudModelClient {
            override val supportsBoundedOutput = true
            override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>) = error("unbounded")
            override suspend fun generateReplyBounded(messages: List<UIMessage>, tools: List<Tool>, maxOutputTokens: Int): UIMessage {
                if ("archiveExpired" !in messages.first().toText()) return UIMessage.assistant("""{"should_send":false}""")
                check(tools.isEmpty() && maxOutputTokens <= 512)
                requests += messages.last().toText()
                return UIMessage.assistant(respond()).copy(usage = TokenUsage(80, 20, 100))
            }
        }
        return CloudAgentKernel(dir, model, masterSecretOverride = "tidy-test", clockMs = { now })
    }

    private suspend fun CloudAgentKernel.closeTest() {
        stopProactiveLoop()
        nativeDialogue.closeAndJoin()
        conversationTagger.closeAndJoin()
        orchestrationStore.close()
        agentRegistry.close()
        supertagStore.close()
    }

    private fun CloudMemoryStore.fromPhone(uid: String) {
        val row = SyncMemoryDto(uid, scope = "long_term", kind = "note", content = "来自手机 $uid")
        assertEquals("applied", applySyncBatch(listOf(MemoryBatchOpDto(uid, uid, op = "upsert", record = row)), "phone").results.single().status)
    }

    @Test
    fun heartbeatTidiesOncePerDayAcrossRestartAndKeepsProtectedRowsOutOfTheRequest(): Unit = runBlocking {
        val dir = Files.createTempDirectory("memory-tidy").toFile()
        var kernel = open(dir)
        try {
            val store = kernel.memoryStore
            val pinned = store.upsertMemory("置顶偏好保留", pinned = true)
            val secret = store.upsertMemory("测试验证码 123456")
            store.upsertMemory("不能整理的手机片段", tags = listOf("private_device"))
            val device = store.upsertMemory("不能整理的手机片段")
            val privateChat = store.upsertMemory("单独会话片段", sourceConversationId = "private:123")
            val short = store.upsertMemory("临时隔离记忆", scope = MemoryScope.SHORT_TERM)
            store.upsertMemory("专职角色内容", agentId = "bot:personal")
            store.fromPhone("a")
            val remote = store.listMemories().single { it.originDeviceId == "phone" }
            val protected = listOf(pinned, secret, device, privateChat, short, remote)
            val reflection = store.listReflectionMemories()
            assertTrue(pinned in reflection && remote in reflection)
            assertTrue(listOf(secret, device, privateChat, short).none { it in reflection })
            val keep = store.upsertMemory("最近在练琴，喜欢晚上练半小时")
            val duplicate = store.upsertMemory("最近在练琴")
            val permanent = store.upsertMemory("喜欢舞台上的暖光")
            val future = store.upsertMemory("临时营业时间截止 2026-12-29")
            val expired = listOf(store.upsertMemory("临时借阅截止 2026-12-21")) +
                (1..6).map { store.upsertMemory("临时活动第 ${it} 期昨天已结束") }
            val originalRev = store.currentMemoryRev()
            val malicious = (protected + keep + permanent + future + expired).joinToString(",") { it.id.toString() }
            respond = { """{"rapport":"最近晚上练琴半小时。","merge":[{"keep":${keep.id},"duplicate":${permanent.id}},{"keep":${keep.id},"duplicate":${duplicate.id}}],"archiveExpired":[$malicious,9999]}""" }
            assertTrue(kernel.runProactiveCycle(now).isEmpty())
            val request = requests.single()
            assertTrue(keep.content in request && duplicate.content in request)
            protected.forEach { assertFalse(it.content in request) }
            assertFalse("专职角色内容" in request)
            val changes = store.getSyncChanges(originalRev).items
            assertTrue(changes.none { it.deleted })
            assertEquals(5, changes.count { it.archived })
            assertEquals((listOf(duplicate) + expired.take(4)).map { it.content }.toSet(),
                changes.filter { it.archived }.map { it.content }.toSet())
            val rapport = changes.single { !it.archived }
            assertEquals("最近晚上练琴半小时。", rapport.content)
            assertTrue(store.listMemories(true).single { it.id == duplicate.id }.archived)
            assertTrue(store.listMemories(true).single { it.id == expired.first().id }.archived)
            assertTrue(listOf(keep, permanent, future).all { it in store.listMemories() })
            assertTrue(protected.all { it in store.listMemories(true) })
            assertTrue(kernel.orchestrationStore.dialogue.page(0, 10).items.isEmpty())
            store.fromPhone("b")
            kernel.closeTest()
            kernel = open(dir)
            now += 3_600_000L
            kernel.tidyMemoriesIfDue(now)
            assertEquals(1, requests.size)

            now += day
            respond = { """{"rapport":"最近喜欢晚上练琴，留半小时给自己。"}""" }
            val rev = kernel.memoryStore.currentMemoryRev()
            kernel.tidyMemoriesIfDue(now)
            val update = kernel.memoryStore.getSyncChanges(rev).items.single()
            assertEquals(rapport.uid, update.uid)
            assertTrue(update.rev > rapport.rev)
            assertTrue(rapport.content in requests.last())
            val locked = kernel.memoryStore.upsertMemory(update.content, pinned = true)
            now += day
            respond = { """{"rapport":"不许覆盖置顶"}""" }
            kernel.tidyMemoriesIfDue(now)
            assertEquals(3, requests.size)
            assertFalse(locked.content in requests.last())
            assertTrue(locked in kernel.memoryStore.listMemories(true))
            assertTrue(kernel.memoryStore.listMemories().none { it.content == "不许覆盖置顶" })
        } finally { kernel.closeTest(); dir.deleteRecursively() }
    }

    @Test
    fun skipsSparseAndBusyPeriodsHonorsBudgetAndRechecksRevisionAfterInference(): Unit = runBlocking {
        val dir = Files.createTempDirectory("memory-budget").toFile()
        val kernel = open(dir)
        try {
            val store = kernel.memoryStore
            val first = store.upsertMemory("最近偶尔会去打球")
            store.upsertMemory("最近在练习游泳")
            kernel.tidyMemoriesIfDue(now)
            assertTrue(requests.isEmpty())
            store.upsertMemory("和朋友每周散步一次")
            now += 3_600_000L
            kernel.orchestrationStore.dialogue.append(DialogueEvent(
                "busy", DialogueEventKinds.USER_MESSAGE, "user", "还在聊天", "topic", createdAtMs = now,
            ))
            kernel.tidyMemoriesIfDue(now)
            assertTrue(requests.isEmpty())
            now += 4 * 3_600_000L
            val gate = kernel.proactiveEngine.restraintGate
            gate.updateConfig(heartbeatMaxTokensPerDay = 1, nowEpochMs = now)
            kernel.tidyMemoriesIfDue(now)
            assertTrue(requests.isEmpty())
            now += 3_600_000L
            gate.updateConfig(heartbeatMaxTokensPerDay = 60_000, nowEpochMs = now)
            val rev = store.currentMemoryRev()
            respond = {
                store.upsertMemory(first.content, pinned = true)
                """{"rapport":"基于过时资料","archiveExpired":[${first.id}]}"""
            }
            kernel.tidyMemoriesIfDue(now)
            assertEquals(1, requests.size)
            val receipt = store.getSyncChanges(rev).items.single()
            assertTrue(receipt.pinned && !receipt.archived)
            assertEquals(100, gate.statusSnapshot(now).heartbeatTokensUsedToday)
            assertEquals(0, gate.statusSnapshot(now).heartbeatTokensReservedToday)
            now += day
            store.upsertMemory("放松时喜欢听鸟鸣")
            respond = { """{"rapport":"测试身份证内容不可写入"}""" }
            kernel.tidyMemoriesIfDue(now)
            assertEquals(2, requests.size)
            assertEquals(receipt.rev + 1L, store.currentMemoryRev())
            assertNotNull(store.listMemories().singleOrNull { it.id == first.id && it.pinned })
        } finally { kernel.closeTest(); dir.deleteRecursively() }
    }
}
