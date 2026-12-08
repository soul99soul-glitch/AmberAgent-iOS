package app.amber.cloud

import app.amber.cloud.proactive.CommitmentExtractor
import app.amber.cloud.proactive.ProactiveRestraintGate
import app.amber.cloud.proactive.ProactiveWakeupStore
import app.amber.cloud.runtime.CloudModelClient
import app.amber.core.model.ConversationMemoryMode
import kotlinx.coroutines.runBlocking
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class CloudPolishGuardsTest {
    @Test
    fun `commitment extractor surfaces sanitized error type without leaking user text or killing worker`() = runBlocking {
        val dir = Files.createTempDirectory("commitment-error-guard").toFile()
        val errors = CopyOnWriteArrayList<Pair<String, String>>()
        var calls = 0
        val wakeupStore = ProactiveWakeupStore(dir.resolve("wakeups.json"))
        val gate = ProactiveRestraintGate(persistenceFile = dir.resolve("restraint.json"))
        val extractor = CommitmentExtractor(
            wakeupStore = wakeupStore,
            restraintGate = gate,
            modelClientProvider = {
                CloudModelClient { _, _ ->
                    calls += 1
                    throw IllegalStateException("upstream failed for 老板 secret=sk-test-12345")
                }
            },
            memoryModeProvider = { ConversationMemoryMode.ENABLED },
            clockMs = { 1_700_000_000_000L },
            onDiagnosticError = { kind, detail -> errors += kind to detail },
        )
        try {
            assertTrue(extractor.enqueue("conv-1", "提醒我明天下午三点给老板发合同", "好的，我记下了"))
            assertTrue(extractor.enqueue("conv-2", "记得后天早上九点提交周报", "没问题"))
            extractor.awaitIdle()

            assertEquals(2, calls, "异常后消费者循环必须继续处理后续消息")
            assertEquals(2, errors.size)
            assertEquals("commitment_extractor_error" to "conv=conv-1, error=IllegalStateException", errors[0])
            assertEquals("commitment_extractor_error" to "conv=conv-2, error=IllegalStateException", errors[1])
            assertFalse(errors.any { it.second.contains("sk-test-12345") || it.second.contains("老板") })
        } finally {
            extractor.close()
            dir.deleteRecursively()
        }
    }
}
