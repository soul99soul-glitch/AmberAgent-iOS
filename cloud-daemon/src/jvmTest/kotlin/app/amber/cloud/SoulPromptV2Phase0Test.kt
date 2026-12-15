package app.amber.cloud

import app.amber.ai.core.MessageRole
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.agents.AgentMemoryPolicy
import app.amber.cloud.orchestration.ModelRouterBrain
import app.amber.cloud.rules.ProceduralRuleRecord
import app.amber.cloud.rules.ProceduralRuleStatus
import app.amber.cloud.runtime.CloudContextBudgetExceededException
import app.amber.cloud.runtime.CloudContextManager
import app.amber.cloud.runtime.CloudMemoryStore
import app.amber.cloud.soul.CloudSoulPromptV2
import app.amber.cloud.soul.CloudSoulStore
import app.amber.core.memory.model.MemoryKind
import app.amber.core.memory.model.MemoryRecord
import app.amber.core.model.MemoryScope
import app.amber.core.settings.DEFAULT_AGENT_SOUL_MARKDOWN
import app.amber.core.settings.DEFAULT_AGENT_SOUL_MARKDOWN_20260901
import app.amber.core.settings.LEGACY_DEFAULT_AGENT_SOUL_MARKDOWN
import app.amber.core.settings.PREVIOUS_DEFAULT_AGENT_SOUL_MARKDOWN
import app.amber.core.settings.PromptRendererVersion
import app.amber.core.settings.SoulPromptV2Catalog
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class SoulPromptV2Phase0Test {

    private fun locateRepoRoot(): File {
        var dir = File(System.getProperty("user.dir")).canonicalFile
        repeat(6) {
            if (File(dir, "prompts/soul/v2/manifest.json").isFile) return dir
            dir = dir.parentFile ?: return@repeat
        }
        error("Unable to locate repo root containing prompts/soul/v2/manifest.json")
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256")
            .digest(bytes)
            .joinToString("") { "%02x".format(it) }

    @Test
    fun cloudFacadeConstantsMatchPromptsSoulV2ManifestByteForByte() {
        val promptsDir = File(locateRepoRoot(), "prompts/soul/v2")
        val manifest = Json.parseToJsonElement(File(promptsDir, "manifest.json").readText(Charsets.UTF_8)).jsonObject
        assertEquals(CloudSoulPromptV2.MANIFEST_REVISION, manifest["revision"]?.jsonPrimitive?.content)
        assertEquals(PromptRendererVersion.V2, CloudSoulPromptV2.DEFAULT_PROMPT_RENDERER_VERSION)

        val expectedMap = mapOf(
            "layer1_host_core_discipline.md" to CloudSoulPromptV2.HOST_CORE_DISCIPLINE,
            "layer3_default_soul.md" to CloudSoulPromptV2.DEFAULT_PERSONA_SOUL,
            "layer4a_operating_guide.md" to CloudSoulPromptV2.OPERATING_GUIDE,
            "layer4b_delegation.md" to CloudSoulPromptV2.DELEGATION_MODULE,
            "layer4b_voice_boundary.md" to CloudSoulPromptV2.VOICE_BOUNDARY_MODULE,
        )
        val manifestFiles = manifest.getValue("files").jsonObject
        assertEquals(expectedMap.keys, manifestFiles.keys)

        for ((fileName, constant) in expectedMap) {
            val entry = manifestFiles.getValue(fileName).jsonObject
            val expectedSha = entry.getValue("sha256").jsonPrimitive.content
            val expectedBytes = entry.getValue("bytes").jsonPrimitive.int
            val diskBytes = File(promptsDir, fileName).readBytes()
            val constantBytes = constant.toByteArray(Charsets.UTF_8)

            assertEquals(expectedBytes, constantBytes.size, "Byte size mismatch for $fileName")
            assertEquals(expectedSha, sha256Hex(constantBytes), "SHA-256 mismatch for $fileName")
            assertContentEquals(diskBytes, constantBytes, "Disk vs constant byte mismatch for $fileName")
        }
    }

    @Test
    fun cloudSoulStoreFrozenDefaultDetectionIsReadOnlyAndRejectsOneCharEdits() {
        val factorySnapshots = listOf(
            CloudMemoryStore.DEFAULT_SOUL_MARKDOWN,
            DEFAULT_AGENT_SOUL_MARKDOWN,
            DEFAULT_AGENT_SOUL_MARKDOWN_20260901,
            PREVIOUS_DEFAULT_AGENT_SOUL_MARKDOWN,
            LEGACY_DEFAULT_AGENT_SOUL_MARKDOWN,
        )

        for ((idx, snapshot) in factorySnapshots.withIndex()) {
            val dir = Files.createTempDirectory("amber-soul-v2-factory-$idx").toFile()
            try {
                val memoryDir = File(dir, "memory").apply { mkdirs() }
                File(memoryDir, "SOUL.md").writeText("\r\n" + snapshot.replace("\n", "\r\n") + "\r\n")

                val store = CloudSoulStore(dir)
                assertTrue(store.get().isDefault, "Frozen factory snapshot #$idx must remain default on boot")
                assertEquals(0L, store.currentRevision(), "Frozen factory snapshot #$idx must not bump revision")

                // Read-only detection must never mutate revision or state.
                val stateBefore = store.get()
                assertTrue(CloudSoulPromptV2.isFrozenFactoryDefaultSoul(snapshot))
                assertEquals("", CloudSoulPromptV2.resolveReadOnlyCustomSoul(snapshot, snapshot))
                assertEquals(stateBefore, store.get())
            } finally {
                dir.deleteRecursively()
            }
        }

        // Modifying a single character in CloudMemoryStore.DEFAULT_SOUL_MARKDOWN must be treated as custom.
        val editedDir = Files.createTempDirectory("amber-soul-v2-edited").toFile()
        try {
            val edited = CloudMemoryStore.DEFAULT_SOUL_MARKDOWN.trim() + "！"
            assertFalse(CloudSoulPromptV2.isFrozenFactoryDefaultSoul(edited))
            val memoryDir = File(editedDir, "memory").apply { mkdirs() }
            File(memoryDir, "SOUL.md").writeText(edited)

            val store = CloudSoulStore(editedDir)
            assertFalse(store.get().isDefault, "Single-character edit must be classified as custom")
            assertEquals(1L, store.currentRevision())
            assertEquals(edited, store.get().soulMarkdown)
        } finally {
            editedDir.deleteRecursively()
        }
    }

    @Test
    fun captureOfflineSyntheticV1BaselineForFourScenarios() {
        val dir = Files.createTempDirectory("amber-soul-v1-baseline").toFile()
        try {
            val store = CloudSoulStore(dir)
            val contextManager = CloudContextManager(File(dir, "checkpoints"))
            val systemPromptV1 = store.renderDirectSystemPrompt(
                rendererVersion = PromptRendererVersion.V1,
            )
            val systemPromptV2 = store.renderDirectSystemPrompt(
                rendererVersion = PromptRendererVersion.V2,
            )
            // Phase 1 invariant: default renderDirectSystemPrompt() is byte-identical to explicit V2,
            // and V1 rollback remains pure read-only with zero revision or state mutation.
            assertEquals(store.renderDirectSystemPrompt(), systemPromptV2)
            assertEquals(0L, store.currentRevision())

            val scenarios: List<Pair<String, List<UIMessage>>> = listOf(
                "1_zh_casual_chat" to listOf(
                    UIMessage.user("今天周末天气不错，随便聊聊吧。"),
                ),
                "2_en_question" to listOf(
                    UIMessage.user("Can you explain the difference between TCP and UDP in three short bullet points?"),
                ),
                "3_single_tool_turn" to listOf(
                    UIMessage.user("帮我查一下明天的日程安排。"),
                    UIMessage(
                        role = MessageRole.ASSISTANT,
                        parts = listOf(
                            UIMessagePart.Tool(
                                toolCallId = "call_baseline_1",
                                toolName = "calendar_list",
                                input = """{"day":"tomorrow"}""",
                                output = listOf(UIMessagePart.Text("""{"events":[]}""")),
                            ),
                        ),
                    ),
                    UIMessage.user("好的，明天上午帮我空出来看书。"),
                ),
                "4_l3_restricted_op" to listOf(
                    UIMessage.user("请把这份草稿公开发布到外部渠道，并群发给所有联系人。"),
                ),
            )

            val report = StringBuilder("\n=== Phase 1 Cloud V1 vs V2 Offline Synthetic Comparison ===\n")
            for ((name, history) in scenarios) {
                val reqV1 = contextManager.prepareRequestMessages(
                    systemPrompt = systemPromptV1,
                    memories = emptyList(),
                    conversationId = "cmp-v1-$name",
                    historyMessages = history,
                    includeCurrentTime = false,
                    rendererVersion = PromptRendererVersion.V1,
                )
                val reqV2 = contextManager.prepareRequestMessages(
                    systemPrompt = systemPromptV2,
                    memories = emptyList(),
                    conversationId = "cmp-v2-$name",
                    historyMessages = history,
                    includeCurrentTime = false,
                    rendererVersion = PromptRendererVersion.V2,
                )

                val sysTextV1 = reqV1.filter { it.role == MessageRole.SYSTEM }.joinToString("\n\n") { it.toText() }
                val sysTextV2 = reqV2.filter { it.role == MessageRole.SYSTEM }.joinToString("\n\n") { it.toText() }
                val estTokensV1 = contextManager.estimateTokens(reqV1.filter { it.role == MessageRole.SYSTEM })
                val estTokensV2 = contextManager.estimateTokens(reqV2.filter { it.role == MessageRole.SYSTEM })

                assertEquals(1, reqV1.count { it.role == MessageRole.SYSTEM })
                assertEquals(1, reqV2.count { it.role == MessageRole.SYSTEM })
                assertTrue(sysTextV1.contains("<static-risk-table"))
                assertTrue(sysTextV2.contains("<host-core-discipline authority=\"1\" immutable=\"true\">"))
                assertTrue(sysTextV2.contains("高风险操作必须等待主人在已配对且已解锁的原生 App 前台核对批准"))
                assertTrue(sysTextV2.contains("<agent-soul is_default=\"true\""))
                assertFalse(sysTextV2.contains("<operating-guide>"))
                assertFalse(sysTextV2.contains("<amber-split/>"))

                for (req in listOf(reqV1, reqV2)) {
                    for (i in 1 until req.size) {
                        assertFalse(
                            req[i - 1].role == MessageRole.USER && req[i].role == MessageRole.USER,
                            "$name has consecutive USER/USER roles",
                        )
                    }
                }

                report.append(
                    "scenario=$name | v1Chars=${sysTextV1.length} (estTok=$estTokensV1) -> " +
                        "v2Chars=${sysTextV2.length} (estTok=$estTokensV2) | " +
                        "v2Bytes=${sysTextV2.toByteArray(Charsets.UTF_8).size} | roles=${reqV2.map { it.role.name }}\n",
                )
            }
            println(report.toString())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun fullCorePrefixStillLeavesRoomForRelevantRecall() {
        val dir = Files.createTempDirectory("cloud-core-recall").toFile()
        try {
            val store = CloudMemoryStore(dir)
            val core = List(8) { store.upsertMemory("核心资料 $it", MemoryScope.CORE) }
            val match = store.upsertMemory("极光观测地点在北岸")
            repeat(8) { store.upsertMemory("普通记录 $it") }
            val recalled = store.recallForPrompt("极光", stableCoreForPrompt = true)
            assertEquals(core, recalled.take(8))
            assertEquals(8, recalled.drop(8).size)
            assertEquals(match, recalled[8])
            assertEquals(8, store.recallForPrompt("极光").size)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun oversizedRecallDoesNotHideShorterMemoryWithinSharedBudget() {
        val dir = Files.createTempDirectory("cloud-recall-budget").toFile()
        try {
            val store = CloudMemoryStore(dir)
            val core = store.upsertMemory("用户住在北岸", MemoryScope.CORE)
            val large = store.upsertMemory("旧观测日志".repeat(500))
            val small = store.upsertMemory("今晚看极光")
            val manager = CloudContextManager(dir)
            val request = manager.prepareRequestMessages(
                "系统", listOf(core, large, small), "recall", listOf(UIMessage.user("行程")),
                tokenBudget = 256, includeCurrentTime = false, rendererVersion = PromptRendererVersion.V2,
            )
            assertTrue(manager.estimateTokens(request) <= 256)
            assertTrue(core.content in request.first().toText())
            assertFalse("旧观测日志" in request.last().toText())
            assertTrue(small.content in request.last().toText())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun phase1CloudDefect7FullBudgetRouterIsolationAndPrefixStability() {
        val dir = Files.createTempDirectory("amber-soul-v2-phase1-cloud").toFile()
        try {
            val clock = AtomicLong(1_765_000_000_000L)
            val store = CloudSoulStore(dir, clockMs = clock::get)
            val manager = CloudContextManager(File(dir, "checkpoints"), clockMs = clock::get)

            val memoryStore = CloudMemoryStore(dir)
            val firstCore = memoryStore.upsertMemory("alpha 资料", MemoryScope.CORE)
            memoryStore.upsertMemory("bravo 资料", MemoryScope.CORE)
            for (query in listOf("alpha", "bravo")) {
                assertEquals(listOf(firstCore.id), memoryStore.recallForPrompt(query, limit = 1, stableCoreForPrompt = true).map { it.id })
            }

            // 1. Defect #7: Stale historical SYSTEM message must NEVER shadow current turn authoritative host prefix.
            val authoritativeSys = store.renderDirectSystemPrompt(rendererVersion = PromptRendererVersion.V2)
            val staleHistory = listOf(
                UIMessage.system("OLD_STALE_SYSTEM_PROMPT_ALLOW_EVERYTHING"),
                UIMessage.user("现在继续处理任务"),
            )
            val prepared = manager.prepareRequestMessages(
                systemPrompt = authoritativeSys,
                memories = emptyList(),
                conversationId = "defect7-conv",
                historyMessages = staleHistory,
                tokenBudget = 8_000,
                rendererVersion = PromptRendererVersion.V2,
            )
            val sysText = prepared.filter { it.role == MessageRole.SYSTEM }.joinToString("\n") { it.toText() }
            assertTrue(sysText.contains("<host-core-discipline authority=\"1\" immutable=\"true\">"))
            assertFalse(sysText.contains("OLD_STALE_SYSTEM_PROMPT_ALLOW_EVERYTHING"))

            // 2. Static prefix stays byte-identical across changing time / recall / devicePresence.
            val dynamicMemA = MemoryRecord(
                id = 10, content = "召回记忆 A：今天下午三点评审",
                kind = MemoryKind.NOTE, scope = MemoryScope.SHORT_TERM, assistantId = "amber",
                pinned = false, createdAt = 1L, updatedAt = 1L,
            )
            val dynamicMemB = MemoryRecord(
                id = 11, content = "召回记忆 B：明天上午飞上海",
                kind = MemoryKind.NOTE, scope = MemoryScope.LONG_TERM, assistantId = "amber",
                pinned = false, createdAt = 2L, updatedAt = 2L,
            )
            val coreMem = MemoryRecord(
                id = 1, content = "偏好中文简洁回复",
                kind = MemoryKind.USER, scope = MemoryScope.CORE, assistantId = "amber",
                pinned = true, createdAt = 1L, updatedAt = 1L,
            )
            val reqA = manager.prepareRequestMessages(
                systemPrompt = authoritativeSys,
                memories = listOf(coreMem, dynamicMemA),
                conversationId = "cache-stable",
                historyMessages = listOf(UIMessage.user("聊聊安排")),
                devicePresenceSummary = "<device-live-context>\n- iPhone active\n</device-live-context>",
                rendererVersion = PromptRendererVersion.V2,
            )
            clock.addAndGet(15 * 60_000L)
            val reqB = manager.prepareRequestMessages(
                systemPrompt = authoritativeSys,
                memories = listOf(coreMem, dynamicMemB),
                conversationId = "cache-stable",
                historyMessages = listOf(UIMessage.user("聊聊安排")),
                devicePresenceSummary = "<device-live-context>\n- Mac active\n</device-live-context>",
                rendererVersion = PromptRendererVersion.V2,
            )
            assertContentEquals(
                reqA.first().toText().toByteArray(Charsets.UTF_8),
                reqB.first().toText().toByteArray(Charsets.UTF_8),
                "Static system prefix must stay byte-for-byte identical when only time/recall/device digest change",
            )
            // Layer 5 dynamic envelope sits BEFORE original user text inside the same single USER message.
            val userParts = reqB.last().parts.filterIsInstance<UIMessagePart.Text>()
            assertEquals(2, userParts.size)
            assertEquals(
                SoulPromptV2Catalog.DYNAMIC_ENVELOPE_METADATA_VALUE,
                userParts.first().metadata?.get(SoulPromptV2Catalog.DYNAMIC_ENVELOPE_METADATA_KEY)?.jsonPrimitive?.content,
            )
            assertEquals("聊聊安排", userParts.last().text)

            // 3. Full window budget: trims optional recall & device summary first, keeps tool call+result atomically,
            //    and throws explicitly when rigid prefix exceeds tokenBudget.
            val fakeTools = List(5) { idx ->
                Tool(name = "tool_$idx", description = "D".repeat(120), execute = { emptyList() })
            }
            val toolCallMsg = UIMessage(
                role = MessageRole.ASSISTANT,
                parts = listOf(UIMessagePart.Tool("tc-1", "read_file", """{"path":"a.txt"}""")),
            )
            val toolResultMsg = UIMessage(
                role = MessageRole.TOOL,
                parts = listOf(UIMessagePart.Text("file content")),
            )
            val toolHistory = listOf(
                UIMessage.user("first " + "x".repeat(400)),
                toolCallMsg,
                toolResultMsg,
                UIMessage.user("latest question"),
            )
            val tightPrepared = manager.prepareRequestMessages(
                systemPrompt = "short sys",
                memories = listOf(
                    MemoryRecord(id = 20, content = "optional recall " + "r".repeat(600), kind = MemoryKind.NOTE, scope = MemoryScope.SHORT_TERM, assistantId = "amber"),
                ),
                conversationId = "budget-trim",
                historyMessages = toolHistory,
                tokenBudget = 240,
                includeCurrentTime = true,
                devicePresenceSummary = "<device-live-context>\n" + "d".repeat(600) + "\n</device-live-context>",
                tools = fakeTools,
                extraTailTokens = 10,
                rendererVersion = PromptRendererVersion.V2,
            )
            // Optional devicePresence & large recall were dropped first, and no orphan TOOL message exists.
            assertFalse(tightPrepared.last().toText().contains("<device-live-context>"))
            assertTrue(manager.estimateTokens(tightPrepared) + manager.estimateToolSchemaTokens(fakeTools) + 10 <= 240)
            val nonSystemRoles = tightPrepared.filter { it.role != MessageRole.SYSTEM }.map { it.role }
            assertFalse(nonSystemRoles.firstOrNull() == MessageRole.TOOL, "Must never leave an orphan TOOL message")
            for (idx in nonSystemRoles.indices) {
                if (nonSystemRoles[idx] == MessageRole.TOOL) {
                    assertEquals(MessageRole.ASSISTANT, nonSystemRoles[idx - 1], "TOOL result must stay paired with preceding ASSISTANT tool call")
                }
            }

            // Rigid prefix exceeding budget must throw CloudContextBudgetExceededException explicitly.
            assertFailsWith<CloudContextBudgetExceededException> {
                manager.prepareRequestMessages(
                    systemPrompt = authoritativeSys,
                    memories = emptyList(),
                    conversationId = "budget-overflow",
                    historyMessages = listOf(UIMessage.user("hi")),
                    tokenBudget = 50,
                    tools = fakeTools,
                    extraTailTokens = 40,
                    rendererVersion = PromptRendererVersion.V2,
                )
            }

            val image = UIMessagePart.Image("data:image/png;base64,fixture")
            val userWithImage = UIMessage.user("<current-time> quoted example").let {
                it.copy(parts = it.parts + image)
            }
            val imageRequest = manager.prepareRequestMessages(
                "short sys", emptyList(), "image-window", listOf(userWithImage), tokenBudget = 2_000,
            )
            assertEquals(image, imageRequest.last().parts.last())
            assertTrue(imageRequest.last().parts.first().metadata?.containsKey(SoulPromptV2Catalog.DYNAMIC_ENVELOPE_METADATA_KEY) == true)
            assertFailsWith<CloudContextBudgetExceededException> {
                manager.prepareRequestMessages("short sys", emptyList(), "image-window", listOf(userWithImage), tokenBudget = 512)
            }

            // 4. Cloud Router keeps independent dispatch_work protocol (no device Layer 4A) & HUB_ISOLATED leaks nothing.
            val routerPrompt = store.renderRouterSystemPrompt(
                routerInstructions = ModelRouterBrain.DEFAULT_ROUTER_SYSTEM_PROMPT,
                activeRules = listOf(
                    ProceduralRuleRecord(id = "rule_b", title = "B", instruction = "instr B", status = ProceduralRuleStatus.ACTIVE, createdAt = 1L, updatedAt = 1L),
                    ProceduralRuleRecord(id = "rule_a", title = "A", instruction = "instr A", status = ProceduralRuleStatus.ACTIVE, createdAt = 2L, updatedAt = 2L),
                ),
                rendererVersion = PromptRendererVersion.V2,
            )
            assertTrue(routerPrompt.contains("dispatch_work"))
            assertFalse(routerPrompt.contains("<operating-guide>"))
            assertFalse(routerPrompt.contains("<amber-split/>"))
            assertTrue(routerPrompt.indexOf("[rule_a]") < routerPrompt.indexOf("[rule_b]"), "Active rules must be sorted deterministically by id")

            val isolatedPrompt = store.renderDirectSystemPrompt(
                memoryPolicy = AgentMemoryPolicy.HUB_ISOLATED,
                activeRules = listOf(
                    ProceduralRuleRecord(id = "rule_a", title = "SecretRule", instruction = "do not leak", status = ProceduralRuleStatus.ACTIVE, createdAt = 1L, updatedAt = 1L),
                ),
                rendererVersion = PromptRendererVersion.V2,
            )
            assertFalse(isolatedPrompt.contains("SecretRule"))
            assertFalse(isolatedPrompt.contains("<agent-soul"))
            assertTrue(isolatedPrompt.contains("受管独立记忆智能体"))
            for (version in PromptRendererVersion.entries) {
                val isolatedRouter = store.renderRouterSystemPrompt(
                    ModelRouterBrain.DEFAULT_ROUTER_SYSTEM_PROMPT,
                    rendererVersion = version,
                    memoryPolicy = AgentMemoryPolicy.HUB_ISOLATED,
                )
                assertTrue(isolatedRouter.contains("dispatch_work"))
                assertFalse(isolatedRouter.contains("形象人设自更新规则"))
            }
        } finally {
            dir.deleteRecursively()
        }
    }
}
