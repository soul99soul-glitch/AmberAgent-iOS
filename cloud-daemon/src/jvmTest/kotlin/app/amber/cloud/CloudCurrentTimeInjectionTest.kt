package app.amber.cloud

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.ChannelKind
import app.amber.cloud.channel.ConversationScope
import app.amber.cloud.channel.InboundMessage
import app.amber.cloud.channel.SenderRole
import app.amber.cloud.config.CloudConfigLoader
import app.amber.cloud.config.CloudDaemonConfig
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.NativeTaskRequest
import app.amber.cloud.orchestration.CloudWorkItemRecord
import app.amber.cloud.orchestration.ExecutionTargetNode
import app.amber.cloud.orchestration.ModelRouterBrain
import app.amber.cloud.orchestration.ModelWorkerTurnRunner
import app.amber.cloud.orchestration.RouterTurnInput
import app.amber.cloud.orchestration.WorkItemState
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudContextManager
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.runtime.formatCurrentTimeTag
import app.amber.cloud.security.EnvelopeCredentialVault
import app.amber.core.memory.model.MemoryRecord
import app.amber.core.model.MemoryKind
import app.amber.core.model.MemoryScope
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.io.File
import java.nio.file.Files
import java.time.Instant
import java.time.ZoneId
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.uuid.Uuid

class CloudCurrentTimeInjectionTest {

    private val tLateNight = Instant.parse("2026-11-28T15:55:12Z").toEpochMilli() // 2026-11-28 23:55 +08:00 (Saturday)
    private val tMorningSec12 = Instant.parse("2026-11-29T02:34:12Z").toEpochMilli() // 2026-11-29 10:34 +08:00 (Sunday)
    private val tMorningSec59 = Instant.parse("2026-11-29T02:34:59Z").toEpochMilli() // same minute

    @Test
    fun formatCurrentTimeTag_usesMinutePrecisionAndConfiguredZone() {
        val shanghai = ZoneId.of("Asia/Shanghai")
        val tag1 = formatCurrentTimeTag(tMorningSec12, shanghai)
        val tag2 = formatCurrentTimeTag(tMorningSec59, shanghai)
        assertEquals("<current-time>2026-11-29 10:34 +08:00 (Asia/Shanghai, Sunday)</current-time>", tag1)
        assertEquals(tag1, tag2, "same minute should render identically without second-level jitter")

        val la = ZoneId.of("America/Los_Angeles")
        assertEquals(
            "<current-time>2026-11-28 18:34 -08:00 (America/Los_Angeles, Saturday)</current-time>",
            formatCurrentTimeTag(tMorningSec12, la),
        )
    }

    @Test
    fun prepareRequestMessages_preservesByteIdenticalSystemPrefixAndAppendsCurrentTimeToLastUserOnly() {
        val dir = Files.createTempDirectory("ctx-time-injection").toFile()
        try {
            val clock = AtomicLong(tLateNight)
            val zone = ZoneId.of("Asia/Shanghai")
            val manager = CloudContextManager(
                checkpointsDir = dir,
                zoneIdProvider = { zone },
                clockMs = clock::get,
            )
            val history = listOf(
                UIMessage.user("昨晚好，准备睡了"),
                UIMessage.assistant("晚安，早点休息"),
                UIMessage.user("早安，现在几点啦？"),
            )
            val dynamicMemory = MemoryRecord(
                id = 1,
                content = "用户昨晚说准备睡觉",
                kind = MemoryKind.NOTE,
                scope = MemoryScope.SHORT_TERM,
                assistantId = "amber",
                pinned = false,
                createdAt = tLateNight,
                updatedAt = tLateNight,
            )

            val firstReq = manager.prepareRequestMessages(
                systemPrompt = "L0 稳定人设前缀",
                memories = listOf(dynamicMemory),
                conversationId = "conv-1",
                historyMessages = history,
            )
            clock.set(tMorningSec12)
            val secondReq = manager.prepareRequestMessages(
                systemPrompt = "L0 稳定人设前缀",
                memories = listOf(dynamicMemory),
                conversationId = "conv-1",
                historyMessages = history,
            )

            // 1. L0 System prompt prefix is byte-for-byte identical across timestamps
            assertEquals(MessageRole.SYSTEM, firstReq.first().role)
            assertEquals(MessageRole.SYSTEM, secondReq.first().role)
            assertEquals(
                firstReq.first().toText(),
                secondReq.first().toText(),
                "SYSTEM prefix must be byte-identical across timestamps to preserve Prompt Cache",
            )
            assertFalse(firstReq.first().toText().contains("<current-time>"))
            assertFalse(secondReq.first().toText().contains("<current-time>"))

            // 2. Earlier USER message stays untouched
            assertEquals("昨晚好，准备睡了", firstReq[1].toText())
            assertEquals("昨晚好，准备睡了", secondReq[1].toText())

            // 3. Final USER message carries both <memory-context> and accurate <current-time> BEFORE original user text (V2 Layer 5)
            val firstLast = firstReq.last().toText()
            val secondLast = secondReq.last().toText()
            assertTrue(firstLast.contains("<memory-context>"))
            assertTrue(firstLast.contains("<current-time>2026-11-28 23:55 +08:00 (Asia/Shanghai, Saturday)</current-time>"))
            assertTrue(firstLast.endsWith("早安，现在几点啦？"), "V2 Layer 5 keeps original user prompt at the tail")
            assertTrue(secondLast.contains("<memory-context>"))
            assertTrue(secondLast.contains("<current-time>2026-11-29 10:34 +08:00 (Asia/Shanghai, Sunday)</current-time>"))
            assertTrue(secondLast.endsWith("早安，现在几点啦？"))

            // 4. Input history objects are never mutated
            assertTrue(history.none { it.toText().contains("<current-time>") })
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun prepareRequestMessages_respectsCustomTimezone() {
        val dir = Files.createTempDirectory("ctx-custom-tz").toFile()
        try {
            val manager = CloudContextManager(
                checkpointsDir = dir,
                zoneIdProvider = { ZoneId.of("America/New_York") },
                clockMs = { tMorningSec12 },
            )
            val req = manager.prepareRequestMessages(
                systemPrompt = "sys",
                memories = emptyList(),
                conversationId = "conv-ny",
                historyMessages = listOf(UIMessage.user("what time is it?")),
            )
            assertEquals("sys", req.first().toText())
            assertTrue(
                req.last().toText().contains("<current-time>2026-11-28 21:34 -05:00 (America/New_York, Saturday)</current-time>"),
                "got: ${req.last().toText()}",
            )
            assertTrue(req.last().toText().endsWith("what time is it?"))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun workerProjectWorkerRequestMessages_injectsTailTimeWithoutMutatingSystemOrStorage() = runBlocking {
        val dir = Files.createTempDirectory("worker-time-injection").toFile()
        val clock = AtomicLong(tLateNight)
        val captured = CopyOnWriteArrayList<List<UIMessage>>()
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { messages, _ ->
                if (messages.first().toText().contains("受管 Worker")) {
                    captured += messages
                    UIMessage.assistant("").copy(
                        parts = listOf(
                            UIMessagePart.Tool(
                                "finish-${System.nanoTime()}",
                                "task_finish",
                                """{"outcome":"completed","summary":"已完成","artifacts":[]}""",
                            )
                        )
                    )
                } else {
                    UIMessage.assistant("{\"tags\":[]}")
                }
            },
            masterSecretOverride = "worker-time-fixture",
            timezone = ZoneId.of("Asia/Tokyo"),
            clockMs = clock::get,
        )
        try {
            val runnerNoMgr = ModelWorkerTurnRunner(
                kernel = kernel.orchestrationKernel,
                modelClient = kernel.modelClient,
                toolRegistry = kernel.toolRegistry,
                contextManager = null,
                zoneIdProvider = { ZoneId.of("Asia/Tokyo") },
                clockMs = clock::get,
            )
            val anchor = UIMessage.user("【Worker 任务简报】\nWorkItemId: wi-1\n核查当前时间")
            val event = UIMessage.user("【任务事件 steer】继续核查")
            val historyWithEvent = listOf(anchor, UIMessage.assistant("收到"), event)

            // 1. Direct projection with and without contextManager
            val req1 = kernel.workerTurnRunner.projectWorkerRequestMessages("sess-1", "wi-1", "worker-sys", historyWithEvent)
            val reqNoMgr = runnerNoMgr.projectWorkerRequestMessages("sess-1", "wi-1", "worker-sys", historyWithEvent)
            clock.set(tMorningSec12)
            val req2 = kernel.workerTurnRunner.projectWorkerRequestMessages("sess-1", "wi-1", "worker-sys", historyWithEvent)

            assertEquals(req1.first().toText(), req2.first().toText(), "Worker SYSTEM prompt must remain byte-identical")
            assertFalse(req1.first().toText().contains("<current-time>"))
            assertEquals(anchor.toText(), req1[1].toText(), "anchor stays untouched when a newer USER event exists")
            assertTrue(req1.last().toText().contains("<current-time>2026-11-29 00:55 +09:00 (Asia/Tokyo, Sunday)</current-time>"))
            assertTrue(req1.last().toText().endsWith("【任务事件 steer】继续核查"))
            assertTrue(reqNoMgr.last().toText().contains("<current-time>2026-11-29 00:55 +09:00 (Asia/Tokyo, Sunday)</current-time>"))
            assertTrue(req2.last().toText().contains("<current-time>2026-11-29 11:34 +09:00 (Asia/Tokyo, Sunday)</current-time>"))
            assertTrue(historyWithEvent.none { it.toText().contains("<current-time>") })

            // 2. No USER message in history -> graceful no-op
            val assistantOnly = kernel.workerTurnRunner.projectWorkerRequestMessages(
                "sess-2",
                "wi-2",
                "worker-sys",
                listOf(UIMessage.assistant("仅助手消息")),
            )
            assertTrue(assistantOnly.none { it.toText().contains("<current-time>") })

            // 3. End-to-end Worker execution verifies persisted conversation storage has no <current-time>
            kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "fixture")
            val device = kernel.gatewayState.loadDevicesStrict().single()
            val task = AgentCentricApi(kernel).tasks.submit(device, NativeTaskRequest("time-wi-1", "检查时间注入", title = "时间测试"))
            withTimeout(15_000) { kernel.router.awaitIdle(includeWorkers = true) }

            val liveReq = captured.single()
            assertFalse(liveReq.first().toText().contains("<current-time>"))
            assertTrue(liveReq.last().toText().contains("<current-time>2026-11-29 11:34 +09:00 (Asia/Tokyo, Sunday)</current-time>"))

            val sessionId = kernel.orchestrationStore.getWorkItem(task.workItem.id)!!.workerSessionId!!
            val stored = kernel.conversationStorage.loadConversation(Uuid.parse(sessionId))!!
            assertTrue(
                stored.messageNodes.none { it.currentMessage.toText().contains("<current-time>") },
                "persisted worker history must never be polluted by <current-time>",
            )
        } finally {
            kernel.router.awaitIdle(includeWorkers = true)
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun routerAndNativeFeedback_injectTailTimeWithoutTouchingSystemOrStorage() = runBlocking {
        val dir = Files.createTempDirectory("router-feedback-time").toFile()
        val clock = AtomicLong(tMorningSec12)
        val routerRequests = CopyOnWriteArrayList<List<UIMessage>>()
        val feedbackRequests = CopyOnWriteArrayList<List<UIMessage>>()
        val routerStarted = CompletableDeferred<Unit>()
        val releaseRouter = CompletableDeferred<Unit>()

        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { messages, _ ->
                val sys = messages.first().toText()
                when {
                    sys.contains("<native-wait-feedback>") -> {
                        feedbackRequests += messages
                        UIMessage.assistant("正在看，稍等一下。")
                    }
                    sys.contains("云端主对话协调层") -> {
                        routerRequests += messages
                        if (!routerStarted.isCompleted) {
                            routerStarted.complete(Unit)
                            releaseRouter.await()
                        }
                        UIMessage.assistant("上午好，现在是 10:34。")
                    }
                    else -> UIMessage.assistant("{\"tags\":[]}")
                }
            },
            masterSecretOverride = "router-time-fixture",
            timezone = ZoneId.of("Asia/Shanghai"),
            clockMs = clock::get,
        )
        try {
            val feedbackClock = AtomicLong(0)
            kernel.nativeDialogue.clockMs = feedbackClock::get
            kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "fixture")
            val device = kernel.gatewayState.loadDevicesStrict().single()

            val receipt = kernel.nativeDialogue.submit(device, "req-time-1", "早安，帮我看看今天日程")
            withTimeout(5_000) { routerStarted.await() }
            feedbackClock.set(1_500)
            kernel.nativeDialogue.evaluateFeedback()
            withTimeout(5_000) { while (feedbackRequests.isEmpty()) delay(10) }
            releaseRouter.complete(Unit)
            withTimeout(5_000) { kernel.router.awaitIdle(includeWorkers = true) }

            val expectedTag = "<current-time>2026-11-29 10:34 +08:00 (Asia/Shanghai, Sunday)</current-time>"
            val routerReq = routerRequests.single()
            assertFalse(routerReq.first().toText().contains("<current-time>"))
            assertEquals(1, routerReq.count { it.toText().contains("<current-time>") })
            assertTrue(routerReq.last().toText().contains(expectedTag))
            assertTrue(routerReq.last().toText().endsWith("早安，帮我看看今天日程"))

            val feedbackReq = feedbackRequests.single()
            assertFalse(feedbackReq.first().toText().contains("<current-time>"))
            assertTrue(feedbackReq.last().toText().contains(expectedTag))

            // Persisted primary conversation stays clean
            val stored = kernel.conversationStorage.loadConversation(app.amber.cloud.channel.PRIMARY_CONVERSATION_ID)!!
            assertTrue(stored.messageNodes.none { it.currentMessage.toText().contains("<current-time>") })

            // Direct ModelRouterBrain with activeTasks also appends single <current-time> on trailing USER message
            val activeTaskReqs = CopyOnWriteArrayList<List<UIMessage>>()
            val brain = ModelRouterBrain(
                modelClient = CloudModelClient { msgs, _ ->
                    activeTaskReqs += msgs
                    UIMessage.assistant("好的")
                },
                routerTools = { kernel.router.routerTools },
                contextManager = kernel.contextManager,
                contextMessages = {
                    listOf(
                        UIMessage.system("router-sys"),
                        UIMessage.user("上一轮问题"),
                        UIMessage.assistant("上一轮回答"),
                    )
                },
                zoneIdProvider = { ZoneId.of("Asia/Shanghai") },
                clockMs = { tMorningSec12 },
            )
            val activeTask = CloudWorkItemRecord(
                workItemId = "wi-99",
                batchId = "batch-99",
                scopeKey = "scope-99",
                taskKey = "task-99",
                taskFingerprint = "fp-99",
                title = "后台核查",
                brief = "核查进展",
                targetNode = ExecutionTargetNode.CloudSubagent(rolePrompt = ""),
                workerSessionId = null,
                state = WorkItemState.entries.first { !it.isTerminal },
                slotHeld = true,
                lastActivityAtMs = tMorningSec12,
                sourceProvenance = emptyList(),
                createdAtMs = tMorningSec12,
                updatedAtMs = tMorningSec12,
            )
            brain.decide(
                RouterTurnInput(
                    events = emptyList(),
                    activeTasks = listOf(activeTask),
                    ownerAuthorizedMessageIds = emptyList(),
                    batchPrompt = "还有进展吗",
                )
            )
            val activeReq = activeTaskReqs.single()
            assertEquals("router-sys", activeReq.first().toText())
            assertEquals("上一轮问题", activeReq[1].toText(), "earlier cached USER turn must not be modified")
            assertEquals(1, activeReq.count { it.toText().contains("<current-time>") })
            assertTrue(activeReq.last().toText().contains(expectedTag))
            assertTrue(activeReq.last().toText().endsWith("还有进展吗"))

            // Direct Agent handleInbound also injects <current-time> via prepareRequestMessages without mutating storage
            val directReqs = CopyOnWriteArrayList<List<UIMessage>>()
            val directKernel = CloudAgentKernel(
                dataDir = Files.createTempDirectory("direct-time").toFile().also { it.deleteOnExit() },
                modelClient = CloudModelClient { msgs, _ ->
                    if (msgs.first().toText().contains("tags")) UIMessage.assistant("{\"tags\":[]}")
                    else {
                        directReqs += msgs
                        UIMessage.assistant("直接回复")
                    }
                },
                masterSecretOverride = "direct-time-fixture",
                timezone = ZoneId.of("UTC"),
                clockMs = { tMorningSec12 },
            )
            try {
                directKernel.handleInbound(
                    InboundMessage(
                        channel = ChannelKind.TELEGRAM,
                        chatId = "c-1",
                        senderId = "u-1",
                        senderRole = SenderRole.OWNER,
                        scope = ConversationScope.DIRECT,
                        messageId = "m-1",
                        text = "现在几点",
                    )
                )
                val directReq = directReqs.first()
                assertFalse(directReq.first().toText().contains("<current-time>"))
                assertTrue(directReq.last().toText().contains("<current-time>2026-11-29 02:34 +00:00 (UTC, Sunday)</current-time>"))
                assertTrue(directReq.last().toText().endsWith("现在几点"))
            } finally {
                directKernel.router.awaitIdle(includeWorkers = true)
                directKernel.nativeDialogue.closeAndJoin()
                directKernel.conversationTagger.closeAndJoin()
                directKernel.agentRegistry.close()
                directKernel.orchestrationStore.close()
                directKernel.supertagStore.close()
            }
        } finally {
            releaseRouter.complete(Unit)
            kernel.router.awaitIdle(includeWorkers = true)
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun configAndLoader_parseTimezoneFromConfigAndEnvAndFallbackSafelyOnInvalidValues() {
        val dir = Files.createTempDirectory("tz-config-test").toFile()
        try {
            val vault = EnvelopeCredentialVault(
                vaultFile = File(dir, "secrets.enc.json"),
                masterSecretOverride = "tz-test-master",
                pbkdf2Iterations = 1_000,
            )

            // 1. Default timezone is Asia/Shanghai and reused by quietHours / interruptionBudget
            val defaultCfg = CloudConfigLoader.loadAndIngest(
                configFile = null,
                env = emptyMap(),
                vault = vault,
            )
            assertEquals("Asia/Shanghai", defaultCfg.timezone)
            assertEquals(ZoneId.of("Asia/Shanghai"), defaultCfg.resolveZoneId())
            assertEquals(ZoneId.of("Asia/Shanghai"), defaultCfg.toQuietHoursConfig().zoneId)
            assertEquals(ZoneId.of("Asia/Shanghai"), defaultCfg.toInterruptionBudgetConfig().zoneId)

            // 2. Reads timezone from JSON config file
            val jsonFile = File(dir, "amberd.json").apply {
                writeText("""{"timezone": "America/Los_Angeles"}""")
            }
            val fromFile = CloudConfigLoader.loadAndIngest(
                configFile = jsonFile,
                env = emptyMap(),
                vault = vault,
            )
            assertEquals("America/Los_Angeles", fromFile.timezone)
            assertEquals(ZoneId.of("America/Los_Angeles"), fromFile.resolveZoneId())
            assertEquals(ZoneId.of("America/Los_Angeles"), fromFile.toQuietHoursConfig().zoneId)
            assertEquals(ZoneId.of("America/Los_Angeles"), fromFile.toInterruptionBudgetConfig().zoneId)

            // 3. AMBER_TIMEZONE env overrides config file
            val fromEnv = CloudConfigLoader.loadAndIngest(
                configFile = jsonFile,
                env = mapOf("AMBER_TIMEZONE" to "Europe/London"),
                vault = vault,
            )
            assertEquals("Europe/London", fromEnv.timezone)
            assertEquals(ZoneId.of("Europe/London"), fromEnv.resolveZoneId())

            // 4. Invalid env value falls back safely to Asia/Shanghai
            val invalidEnv = CloudConfigLoader.loadAndIngest(
                configFile = jsonFile,
                env = mapOf("AMBER_TIMEZONE" to "Mars/Olympus_Mons"),
                vault = vault,
            )
            assertEquals("Asia/Shanghai", invalidEnv.timezone)
            assertEquals(ZoneId.of("Asia/Shanghai"), invalidEnv.resolveZoneId())

            // 5. Invalid config file value falls back safely to Asia/Shanghai
            val badFile = File(dir, "bad.env").apply {
                writeText("timezone=Not/A_Real_Zone\n")
            }
            val invalidFile = CloudConfigLoader.loadAndIngest(
                configFile = badFile,
                env = emptyMap(),
                vault = vault,
            )
            assertEquals("Asia/Shanghai", invalidFile.timezone)
            assertEquals(ZoneId.of("Asia/Shanghai"), invalidFile.resolveZoneId())

            // 6. Direct CloudDaemonConfig with blank or invalid timezone also resolves safely
            assertEquals(ZoneId.of("Asia/Shanghai"), CloudDaemonConfig(timezone = "").resolveZoneId())
            assertEquals(ZoneId.of("Asia/Shanghai"), CloudDaemonConfig(timezone = "   ").resolveZoneId())
            assertEquals(ZoneId.of("Asia/Shanghai"), CloudDaemonConfig(timezone = "Invalid/Zone").resolveZoneId())
        } finally {
            dir.deleteRecursively()
        }
    }
}
