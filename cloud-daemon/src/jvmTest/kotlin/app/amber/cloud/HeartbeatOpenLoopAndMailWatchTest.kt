package app.amber.cloud

import app.amber.ai.core.TokenUsage
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.cloud.channel.ChannelConnector
import app.amber.cloud.channel.ChannelIngress
import app.amber.cloud.channel.ChannelKind
import app.amber.cloud.channel.OutboundMessage
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.DeviceCallResultRequest
import app.amber.cloud.gateway.PushMessagePayload
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.DIALOGUE_FEATURE_REPLY_REF_V1
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.orchestration.DialoguePage
import app.amber.cloud.orchestration.DialogueReplyRefInput
import app.amber.cloud.orchestration.MailWatchFilter
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.OpenLoopStore
import app.amber.cloud.proactive.CloudProactiveL2Judge
import app.amber.cloud.proactive.CloudTokenBudgetExecutor
import app.amber.cloud.proactive.HeartbeatConfig
import app.amber.cloud.proactive.HeartbeatTickOutcome
import app.amber.cloud.proactive.InterruptionBudgetConfig
import app.amber.cloud.proactive.L1DeterministicFilter
import app.amber.cloud.proactive.ProactiveEngine
import app.amber.cloud.proactive.ProactiveRestraintGate
import app.amber.cloud.proactive.PublicEvidenceFetchResult
import app.amber.cloud.proactive.QuietHoursConfig
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.patch
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class HeartbeatOpenLoopAndMailWatchTest {

    private val shanghai = ZoneId.of("Asia/Shanghai")
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    private fun epochMsAt(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        LocalDateTime.of(year, month, day, hour, minute).atZone(shanghai).toInstant().toEpochMilli()

    private class BoundedStubModelClient(
        private val onCall: suspend (messages: List<UIMessage>, maxOutputTokens: Int) -> UIMessage,
    ) : CloudModelClient {
        val recordedMaxTokens = CopyOnWriteArrayList<Int>()
        val callCount = AtomicInteger(0)

        override val supportsBoundedOutput: Boolean = true

        override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>): UIMessage {
            callCount.incrementAndGet()
            return onCall(messages, 512)
        }

        override suspend fun generateReplyBounded(
            messages: List<UIMessage>,
            tools: List<Tool>,
            maxOutputTokens: Int,
        ): UIMessage {
            callCount.incrementAndGet()
            recordedMaxTokens.add(maxOutputTokens)
            return onCall(messages, maxOutputTokens)
        }
    }

    private class RecordingConnector(override val kind: ChannelKind = ChannelKind.FEISHU) : ChannelConnector {
        val sent = CopyOnWriteArrayList<OutboundMessage>()
        override fun attachIngress(ingress: ChannelIngress) = Unit
        override suspend fun start() = Unit
        override suspend fun stop() = Unit
        override suspend fun send(message: OutboundMessage): Result<String> {
            sent.add(message)
            return Result.success("msg-${sent.size}")
        }
    }

    private fun closeKernel(kernel: CloudAgentKernel) {
        kernel.stopProactiveLoop()
        kernel.conversationTagger.close()
        kernel.agentRegistry.close()
        kernel.orchestrationStore.close()
        kernel.supertagStore.close()
    }

    @Test
    fun `restraint PATCH validates strict types persists across restart rejects failed disk write and resists clock rollback`() = runBlocking {
        val dir = Files.createTempDirectory("heartbeat-restraint-test").toFile()
        val now = AtomicLong(epochMsAt(2026, 11, 29, 10, 0))
        val gateFile = File(File(dir, "proactive").also { it.mkdirs() }, "restraint-gate.json")
        val model = BoundedStubModelClient { _, _ -> UIMessage.assistant("{}") }
        val engine = ProactiveEngine(
            l1Filter = L1DeterministicFilter(persistenceFile = File(dir, "proactive/l1-filter.json")),
            l2Judge = CloudProactiveL2Judge(model),
            restraintGate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(zoneId = shanghai),
                budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
                persistenceFile = gateFile,
                heartbeatSeed = HeartbeatConfig(), // default 0
            ),
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = model,
            masterSecretOverride = "hb-restraint-secret",
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
        )
        try {
            val ios = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
            testApplication {
                application { configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel)) }

                // 1. Fresh install default interval == 0 (disabled)
                val s0 = json.parseToJsonElement(
                    client.get("/v2/proactive/summary") { bearerAuth(ios.token) }.bodyAsText()
                ).jsonObject["restraint"]!!.jsonObject
                assertEquals(0, s0["heartbeatIntervalMinutes"]!!.jsonPrimitive.int)
                assertEquals(8, s0["heartbeatMaxDigsPerDay"]!!.jsonPrimitive.int)
                assertEquals(60_000, s0["heartbeatMaxTokensPerDay"]!!.jsonPrimitive.int)
                assertEquals(2, s0["heartbeatMaxDeliveriesPerDay"]!!.jsonPrimitive.int)

                // 2. Illegal types, decimals, and out-of-range values reject entire payload with 400
                val badPayloads = listOf(
                    """{"heartbeatIntervalMinutes":"30"}""",
                    """{"heartbeatIntervalMinutes":30.5}""",
                    """{"heartbeatIntervalMinutes":14}""",
                    """{"heartbeatIntervalMinutes":1441}""",
                    """{"heartbeatIntervalMinutes":null}""",
                    """{"heartbeatIntervalMinutes":30,"heartbeatMaxDigsPerDay":49}""",
                    """{"heartbeatMaxTokensPerDay":500001}""",
                    """{"heartbeatMaxDeliveriesPerDay":6}""",
                )
                for (payload in badPayloads) {
                    val resp = client.patch("/v2/proactive/restraint") {
                        bearerAuth(ios.token)
                        contentType(ContentType.Application.Json)
                        setBody(payload)
                    }
                    assertEquals(400, resp.status.value, "Expected 400 for payload=$payload")
                }
                assertEquals(0, kernel.proactiveEngine.restraintGate.heartbeatConfig.intervalMinutes, "Rejected PATCH must not mutate memory")

                // 3. Valid PATCH persists atomically and survives restart even with a different seed
                val okPatch = client.patch("/v2/proactive/restraint") {
                    bearerAuth(ios.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"heartbeatIntervalMinutes":120,"heartbeatMaxDigsPerDay":12,"heartbeatMaxTokensPerDay":80000,"heartbeatMaxDeliveriesPerDay":3}""")
                }
                assertEquals(200, okPatch.status.value)
                val patched = json.parseToJsonElement(okPatch.bodyAsText()).jsonObject["restraint"]!!.jsonObject
                assertEquals(120, patched["heartbeatIntervalMinutes"]!!.jsonPrimitive.int)
                assertEquals(12, patched["heartbeatMaxDigsPerDay"]!!.jsonPrimitive.int)
                assertEquals(80_000, patched["heartbeatMaxTokensPerDay"]!!.jsonPrimitive.int)
                assertEquals(3, patched["heartbeatMaxDeliveriesPerDay"]!!.jsonPrimitive.int)
            }

            // Reload with a DIFFERENT seed (30 min): user's persisted choice (120 min) must win
            val reloaded = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(zoneId = shanghai),
                budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
                persistenceFile = gateFile,
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30, maxDigsPerDay = 6),
            )
            assertEquals(120, reloaded.heartbeatConfig.intervalMinutes)
            assertEquals(12, reloaded.heartbeatConfig.maxDigsPerDay)

            // Old JSON missing heartbeat fields inherits seed defaults without crashing
            val legacyFile = File(dir, "legacy-restraint.json")
            legacyFile.writeText("""{"version":1,"quietHoursEnabled":true,"dailyMaxPushes":4}""")
            val fromLegacy = ProactiveRestraintGate(
                persistenceFile = legacyFile,
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30, maxDigsPerDay = 7),
            )
            assertEquals(30, fromLegacy.heartbeatConfig.intervalMinutes)
            assertEquals(7, fromLegacy.heartbeatConfig.maxDigsPerDay)

            // Failed disk write leaves memory completely unchanged
            val blockingDir = File(dir, "unwritable-gate-target").also { it.mkdirs() }
            val failingGate = ProactiveRestraintGate(
                persistenceFile = blockingDir, // writing temp/rename onto existing non-empty/dir fails
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 0),
            )
            // Make child file inside blockingDir so atomic rename over non-empty directory fails reliably on macOS/Linux
            File(blockingDir, "keep").writeText("lock")
            var threw = false
            try {
                failingGate.updateConfig(heartbeatIntervalMinutes = 60)
            } catch (_: Exception) {
                threw = true
            }
            assertTrue(threw, "Expected disk write failure over non-empty directory")
            assertEquals(0, failingGate.heartbeatConfig.intervalMinutes, "Memory must stay untouched when disk write fails")

            // Clock jump forward processes only current tick; clock rollback never reopens daily quota
            val day1Noon = epochMsAt(2026, 11, 29, 12, 0)
            assertTrue(reloaded.isHeartbeatTickDue(day1Noon))
            assertTrue(reloaded.tryConsumeHeartbeatDig(day1Noon))
            assertEquals(1, reloaded.statusSnapshot(day1Noon).heartbeatDigsToday)
            // Rollback to previous day -> must NOT reset digs to 0
            val rolledBack = epochMsAt(2026, 11, 28, 12, 0)
            assertFalse(reloaded.isHeartbeatTickDue(rolledBack))
            assertEquals(1, reloaded.statusSnapshot(rolledBack).heartbeatDigsToday)
            // Advance to next day -> resets cleanly
            val day2Noon = epochMsAt(2026, 11, 30, 12, 0)
            assertTrue(reloaded.isHeartbeatTickDue(day2Noon))
            assertEquals(0, reloaded.statusSnapshot(day2Noon).heartbeatDigsToday)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `token budget executor reserves upper bound settles actual usage and charges upper bound on missing usage or error`() = runBlocking {
        val dir = Files.createTempDirectory("heartbeat-token-budget").toFile()
        val nowMs = epochMsAt(2026, 11, 29, 11, 0)
        val gate = ProactiveRestraintGate(
            quietHours = QuietHoursConfig(zoneId = shanghai),
            budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
            persistenceFile = File(dir, "restraint-gate.json"),
            heartbeatSeed = HeartbeatConfig(intervalMinutes = 30, maxTokensPerDay = 1_500),
        )
        try {
            // 1. Provider without bounded output support is skipped (0 calls, 0 tokens)
            val unboundedCalls = AtomicInteger(0)
            val unbounded = CloudModelClient { _, _ ->
                unboundedCalls.incrementAndGet()
                UIMessage.assistant("ok")
            }
            assertNull(
                CloudTokenBudgetExecutor.executeBounded(
                    client = unbounded,
                    restraintGate = gate,
                    messages = listOf(UIMessage.user("hello")),
                    maxOutputTokens = 200,
                    nowEpochMs = nowMs,
                )
            )
            assertEquals(0, unboundedCalls.get())
            assertEquals(0, gate.statusSnapshot(nowMs).heartbeatTokensUsedToday)

            // 2. Bounded provider returns real TokenUsage -> excess reservation refunded
            val withUsage = BoundedStubModelClient { _, _ ->
                UIMessage.assistant("delta").copy(usage = TokenUsage(promptTokens = 120, completionTokens = 80, totalTokens = 200))
            }
            val r1 = CloudTokenBudgetExecutor.executeBounded(
                client = withUsage,
                restraintGate = gate,
                messages = listOf(UIMessage.user("check release")),
                maxOutputTokens = 300,
                nowEpochMs = nowMs,
            )
            assertNotNull(r1)
            assertEquals(listOf(300), withUsage.recordedMaxTokens)
            assertEquals(200, gate.statusSnapshot(nowMs).heartbeatTokensUsedToday)

            // 3. Missing usage conservatively charges full reserved upper bound
            val noUsage = BoundedStubModelClient { _, _ -> UIMessage.assistant("no-usage") }
            val expectedUpper = CloudTokenBudgetExecutor.estimateInputTokensUpperBound(listOf(UIMessage.user("check again"))) + 256
            val r2 = CloudTokenBudgetExecutor.executeBounded(
                client = noUsage,
                restraintGate = gate,
                messages = listOf(UIMessage.user("check again")),
                maxOutputTokens = 256,
                nowEpochMs = nowMs,
            )
            assertNotNull(r2)
            assertEquals(200 + expectedUpper, gate.statusSnapshot(nowMs).heartbeatTokensUsedToday)

            // 4. Exhausted daily budget blocks further optional calls
            val blocked = CloudTokenBudgetExecutor.executeBounded(
                client = withUsage,
                restraintGate = gate,
                messages = listOf(UIMessage.user("exceeds remaining")),
                maxOutputTokens = 1_200,
                nowEpochMs = nowMs,
            )
            assertNull(blocked)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `open loop policy table public dig fingerprint dedup 72h reactivation and replyTo feature negotiation`() = runBlocking {
        val dir = Files.createTempDirectory("heartbeat-openloop-policy").toFile()
        val now = AtomicLong(epochMsAt(2026, 11, 29, 9, 0))
        val judgeCalls = AtomicInteger(0)
        var judgeMode = "paraphrase"
        val model = BoundedStubModelClient { _, _ ->
            judgeCalls.incrementAndGet()
            val body = if (judgeMode == "paraphrase") {
                """{"has_substantial_delta":false,"title":"无变化","summary":"仅改写","delivery_text":"","score":8,"resolves_loop":false}"""
            } else {
                """{"has_substantial_delta":true,"title":"版本已发布","summary":"v2.1 已正式发布","delivery_text":"查到 v2.1 已于今天上午正式发布，出处：https://example.org/release","score":16,"resolves_loop":true}"""
            }
            UIMessage.assistant(body).copy(usage = TokenUsage(promptTokens = 150, completionTokens = 60, totalTokens = 210))
        }
        val engine = ProactiveEngine(
            l1Filter = L1DeterministicFilter(persistenceFile = File(dir, "proactive/l1-filter.json")),
            l2Judge = CloudProactiveL2Judge(model),
            restraintGate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(zoneId = shanghai),
                budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
                persistenceFile = File(dir, "proactive/restraint-gate.json"),
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
            ),
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = model,
            masterSecretOverride = "hb-openloop-secret",
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
        )
        try {
            val ios = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
            val convId = "conv-public-a"
            val anchorEvent = DialogueEvent(
                id = "evt-q1",
                kind = DialogueEventKinds.USER_MESSAGE,
                role = "user",
                text = "Amber v2.1 发布了没有？",
                topicId = "topic-1",
                conversationId = convId,
                ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
            )
            assertTrue(kernel.orchestrationStore.dialogue.append(anchorEvent))
            val anchorSeq = kernel.orchestrationStore.dialogue.findEvent("evt-q1")!!.seq

            // 1. Policy check: c=5 (4..6) waits >= 2h, maxAttempts=1; casual s=1 -> observing 72h, 0 searches
            val partial = kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = ios.deviceId,
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-q1",
                anchorPreview = anchorEvent.text,
                questionSummary = "确认部分参数",
                answerSummary = "已回答一半",
                intent = "partial",
                completeness = 5,
                stakes = 2,
                searchQuery = "partial query",
                sourceHeadSeq = anchorSeq,
                nowMs = now.get(),
            )!!
            assertEquals(1, partial.maxAttempts)
            assertEquals(now.get() + OpenLoopStore.PARTIAL_REPLY_DELAY_MS, partial.nextCheckAtMs)

            val casual = kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = ios.deviceId,
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-q1",
                anchorPreview = anchorEvent.text,
                questionSummary = "随口问一句天气趋势",
                answerSummary = "大概晴天",
                intent = "casual",
                completeness = 4,
                stakes = 1,
                searchQuery = "weather trend",
                sourceHeadSeq = anchorSeq,
                nowMs = now.get(),
            )!!
            assertEquals(OpenLoopRecord.STATUS_OBSERVING, casual.status)
            assertEquals(0, casual.maxAttempts)
            assertEquals(now.get() + OpenLoopStore.OBSERVING_LIFETIME_MS, casual.expiresAtMs)

            // Reactivate observing item within 72h on relevant re-ask -> restores at most 1 check
            val reactivated = kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = ios.deviceId,
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-q1",
                anchorPreview = "再确认下天气趋势",
                questionSummary = "再确认下天气趋势",
                answerSummary = "仍未确认",
                intent = "casual_reask",
                completeness = 3,
                stakes = 2,
                searchQuery = "weather trend detail",
                sourceHeadSeq = anchorSeq,
                nowMs = now.get() + 3_600_000L,
                existingLoopId = casual.id,
            )!!
            assertEquals(OpenLoopRecord.STATUS_ACTIVE, reactivated.status)
            assertEquals(1, reactivated.maxAttempts)
            assertEquals(1, reactivated.reactivatedCount)
            // Close partial & reactivated so we focus deterministically on c=3 loop
            kernel.orchestrationStore.openLoops.closeLoop(partial.id, OpenLoopRecord.STATUS_RESOLVED, now.get())
            kernel.orchestrationStore.openLoops.closeLoop(reactivated.id, OpenLoopRecord.STATUS_RESOLVED, now.get())

            // 2. Create c=3, s=3 loop (max 2 attempts, >=6h apart)
            val mainLoop = kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = ios.deviceId,
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-q1",
                anchorPreview = anchorEvent.text,
                questionSummary = "Amber v2.1 发布了没有",
                answerSummary = "暂未查到发布公告",
                intent = "release_check",
                completeness = 3,
                stakes = 3,
                searchQuery = "Amber v2.1 release",
                sourceHeadSeq = anchorSeq,
                nowMs = now.get(),
            )!!
            assertEquals(2, mainLoop.maxAttempts)

            var currentEvidence = PublicEvidenceFetchResult(
                sourceLabel = "公开网页",
                sourceUrl = "https://example.org/release?utm_source=feed",
                factId = "release-v21",
                factVersion = "v1",
                normalizedText = "Updated: 2026-11-29 09:00 Current latest version is v2.0",
                rawSnippet = "Current latest version is v2.0",
            )
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = { currentEvidence }

            // Tick 1: paraphrase / no substantial delta -> silent, records fingerprint and schedules +6h retry
            val tick1 = kernel.runHeartbeatDigTick(now.get())
            assertIs<HeartbeatTickOutcome.NoDeltaSilent>(tick1)
            assertEquals(1, judgeCalls.get())

            // Tick 2 at +6h: only tracking param & updated timestamp changed -> SAME fingerprint -> 0 model call!
            now.addAndGet(6L * 3_600_000L)
            currentEvidence = currentEvidence.copy(
                sourceUrl = "https://example.org/release?utm_source=twitter&fbclid=xyz",
                normalizedText = "Updated: 2026-11-29 15:00 Current latest version is v2.0",
            )
            val tick2 = kernel.runHeartbeatDigTick(now.get())
            assertIs<HeartbeatTickOutcome.NoDeltaSilent>(tick2)
            assertEquals("fingerprint_unchanged", tick2.reason)
            assertEquals(1, judgeCalls.get(), "Unchanged fingerprint must invoke 0 model calls")

            // Create a fresh c=3 loop for genuine new fact delivery with replyTo anchor
            val loop2 = kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = ios.deviceId,
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-q1",
                anchorPreview = anchorEvent.text,
                questionSummary = "Amber v2.1 发布了没有",
                answerSummary = "暂未查到",
                intent = "release_check_2",
                completeness = 2,
                stakes = 3,
                searchQuery = "Amber v2.1 release",
                sourceHeadSeq = anchorSeq,
                nowMs = now.get() + 35 * 60_000L,
            )!!
            now.addAndGet(35 * 60_000L)
            judgeMode = "delta"
            currentEvidence = PublicEvidenceFetchResult(
                sourceLabel = "公开网页",
                sourceUrl = "https://example.org/release",
                factId = "release-v21",
                factVersion = "v2.1",
                normalizedText = "Amber v2.1 released today",
                rawSnippet = "Amber v2.1 released today",
            )
            val tick3 = kernel.runHeartbeatDigTick(now.get())
            val published = assertIs<HeartbeatTickOutcome.Published>(tick3)
            assertEquals(loop2.id, published.loopId)
            assertFalse(published.isPrivate)

            // 3. HTTP feature negotiation: reply-ref-v1 echoes header and returns replyTo; legacy & non-feature omit replyTo
            testApplication {
                application { configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel)) }

                val withFeature = client.get("/v2/dialogue/events?after=0&limit=50&conversationId=$convId") {
                    bearerAuth(ios.token)
                    header("X-Amber-Dialogue-Version", "1")
                    header("X-Amber-Dialogue-Features", "$DIALOGUE_FEATURE_REPLY_REF_V1,unknown-future-v9")
                }
                assertEquals(200, withFeature.status.value)
                assertEquals(DIALOGUE_FEATURE_REPLY_REF_V1, withFeature.headers["X-Amber-Dialogue-Features"])
                val pageWithFeature = json.decodeFromString<DialoguePage>(withFeature.bodyAsText())
                val proactiveEv = pageWithFeature.items.single { it.id == published.eventId }
                assertEquals("evt-q1", proactiveEv.replyTo?.eventId)
                assertEquals(convId, proactiveEv.replyTo?.conversationId)

                val withoutFeature = client.get("/v2/dialogue/events?after=0&limit=50&conversationId=$convId") {
                    bearerAuth(ios.token)
                    header("X-Amber-Dialogue-Version", "1")
                }
                assertNull(withoutFeature.headers["X-Amber-Dialogue-Features"])
                val pageWithoutFeature = json.decodeFromString<DialoguePage>(withoutFeature.bodyAsText())
                assertNull(pageWithoutFeature.items.single { it.id == published.eventId }.replyTo)

                // Legacy client hides proactive_message BEFORE LIMIT and still gets normal user_message
                val legacy = client.get("/v2/dialogue/events?after=0&limit=1&conversationId=$convId") {
                    bearerAuth(ios.token)
                }
                val legacyPage = json.decodeFromString<DialoguePage>(legacy.bodyAsText())
                assertEquals(1, legacyPage.items.size)
                assertEquals("evt-q1", legacyPage.items.single().id)

                // POST /v2/dialogue/messages with valid replyTo + fingerprint conflict 409 on different replyTo
                val rOk = client.post("/v2/dialogue/messages") {
                    bearerAuth(ios.token)
                    header("X-Amber-Dialogue-Version", "1")
                    header("X-Amber-Dialogue-Features", DIALOGUE_FEATURE_REPLY_REF_V1)
                    contentType(ContentType.Application.Json)
                    setBody(
                        """{"requestId":"req-reply-1","text":"跟进一下","conversationId":"$convId","replyTo":{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","eventId":"evt-q1"}}"""
                    )
                }
                assertEquals(202, rOk.status.value)
                val rConflict = client.post("/v2/dialogue/messages") {
                    bearerAuth(ios.token)
                    header("X-Amber-Dialogue-Version", "1")
                    contentType(ContentType.Application.Json)
                    setBody(
                        """{"requestId":"req-reply-1","text":"跟进一下","conversationId":"$convId","replyTo":{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","eventId":"${published.eventId}"}}"""
                    )
                }
                assertEquals(409, rConflict.status.value)
                // Cross-conversation or missing reply target -> 400 reply_target_unavailable
                val rCross = client.post("/v2/dialogue/messages") {
                    bearerAuth(ios.token)
                    header("X-Amber-Dialogue-Version", "1")
                    contentType(ContentType.Application.Json)
                    setBody(
                        """{"requestId":"req-reply-cross","text":"跨会话","conversationId":"other-conv","replyTo":{"conversationId":"$convId","originLedgerId":"$DEFAULT_CLOUD_ORIGIN_LEDGER_ID","eventId":"evt-q1"}}"""
                    )
                }
                assertEquals(400, rCross.status.value)
            }
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `pre-publish revalidation aborts when user resolves mid-flight and preserves evidence on unrelated topic B`() = runBlocking {
        val dir = Files.createTempDirectory("heartbeat-revalidation-race").toFile()
        val now = AtomicLong(epochMsAt(2026, 11, 29, 10, 0))
        val fetchCount = AtomicInteger(0)
        val model = BoundedStubModelClient { _, _ ->
            UIMessage.assistant(
                """{"has_substantial_delta":true,"title":"核查进展","summary":"发现更新","delivery_text":"查到最新进展：交付日期改到 12 月 5 日","score":16,"resolves_loop":true}"""
            ).copy(usage = TokenUsage(promptTokens = 100, completionTokens = 50, totalTokens = 150))
        }
        val engine = ProactiveEngine(
            l1Filter = L1DeterministicFilter(persistenceFile = File(dir, "proactive/l1-filter.json")),
            l2Judge = CloudProactiveL2Judge(model),
            restraintGate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(zoneId = shanghai),
                budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
                persistenceFile = File(dir, "proactive/restraint-gate.json"),
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
            ),
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = model,
            masterSecretOverride = "hb-race-secret",
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
        )
        try {
            val convA = "conv-race-a"
            kernel.orchestrationStore.dialogue.append(
                DialogueEvent(id = "q-a1", kind = DialogueEventKinds.USER_MESSAGE, role = "user", text = "查一下 A 项目状态", topicId = "t1", conversationId = convA)
            )
            val seq1 = kernel.orchestrationStore.dialogue.findEvent("q-a1")!!.seq
            val loopResolve = kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = "owner",
                conversationId = convA,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "q-a1",
                anchorPreview = "查一下 A 项目状态",
                questionSummary = "A 项目状态",
                answerSummary = "未知",
                intent = "check",
                completeness = 2,
                stakes = 3,
                searchQuery = "project A",
                sourceHeadSeq = seq1,
                nowMs = now.get(),
            )!!

            // Scenario 1: Block fetch, user says "我看到了，解决了，不用再查" -> abort and resolve
            val fetchStarted1 = CompletableDeferred<Unit>()
            val releaseFetch1 = CompletableDeferred<Unit>()
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                fetchCount.incrementAndGet()
                fetchStarted1.complete(Unit)
                releaseFetch1.await()
                PublicEvidenceFetchResult("公开网页", "https://example.org/a", "a", "v2", "Project A updated", "Project A updated")
            }
            val job1 = async(Dispatchers.Default) { kernel.runHeartbeatDigTick(now.get()) }
            withTimeout(2_000) { fetchStarted1.await() }
            kernel.orchestrationStore.dialogue.append(
                DialogueEvent(id = "u-resolve", kind = DialogueEventKinds.USER_MESSAGE, role = "user", text = "我看到了，已经解决了，不用再查", topicId = "t2", conversationId = convA)
            )
            releaseFetch1.complete(Unit)
            val outcome1 = job1.await()
            val aborted = assertIs<HeartbeatTickOutcome.AbortedBeforePublish>(outcome1)
            assertEquals("user_resolved_before_publish", aborted.reason)
            assertEquals(OpenLoopRecord.STATUS_RESOLVED, kernel.orchestrationStore.openLoops.getLoop(loopResolve.id)?.status)
            assertTrue(kernel.orchestrationStore.dialogue.page(0, 100, conversationId = convA).items.none { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE })

            // Scenario 2: Block fetch, user chats about unrelated topic B -> defer & preserve evidence; next tick publishes without re-fetching!
            now.addAndGet(35 * 60_000L)
            val seq2 = kernel.orchestrationStore.dialogue.latestOwnerUserEvent(convA)!!.seq
            val loopUnrelated = kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = "owner",
                conversationId = convA,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "q-a1",
                anchorPreview = "查一下 A 项目状态",
                questionSummary = "A 项目日期",
                answerSummary = "未知",
                intent = "check_b",
                completeness = 2,
                stakes = 3,
                searchQuery = "project A date",
                sourceHeadSeq = seq2,
                nowMs = now.get(),
            )!!
            val fetchStarted2 = CompletableDeferred<Unit>()
            val releaseFetch2 = CompletableDeferred<Unit>()
            val fetchBefore2 = fetchCount.get()
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                fetchCount.incrementAndGet()
                fetchStarted2.complete(Unit)
                releaseFetch2.await()
                PublicEvidenceFetchResult("公开网页", "https://example.org/a2", "a2", "v3", "Date moved to Dec 5", "Date moved to Dec 5")
            }
            val job2 = async(Dispatchers.Default) { kernel.runHeartbeatDigTick(now.get()) }
            withTimeout(2_000) { fetchStarted2.await() }
            kernel.orchestrationStore.dialogue.append(
                DialogueEvent(id = "u-topic-b", kind = DialogueEventKinds.USER_MESSAGE, role = "user", text = "晚饭吃什么好？", topicId = "t3", conversationId = convA)
            )
            releaseFetch2.complete(Unit)
            val outcome2 = job2.await()
            assertIs<HeartbeatTickOutcome.DeferredForNewConversation>(outcome2)
            assertEquals(fetchBefore2 + 1, fetchCount.get())
            assertEquals(1, kernel.orchestrationStore.openLoops.listPendingEvidence(loopUnrelated.id, now.get()).size)

            // Next eligible tick reuses preserved evidence with ZERO additional outbound fetches and publishes!
            now.addAndGet(35 * 60_000L)
            val outcome3 = kernel.runHeartbeatDigTick(now.get())
            val published = assertIs<HeartbeatTickOutcome.Published>(outcome3)
            assertEquals(loopUnrelated.id, published.loopId)
            assertEquals(fetchBefore2 + 1, fetchCount.get(), "Preserved evidence must be reused without repeating outbound search")
            assertEquals(1, kernel.orchestrationStore.dialogue.page(0, 100, conversationId = convA).items.count { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE })
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `mail watch handles two-page history pagination expired 404 gap rebuild 20-loop cap and zero private leakage`() = runBlocking {
        val dir = Files.createTempDirectory("heartbeat-mailwatch-m2b").toFile()
        val now = AtomicLong(epochMsAt(2026, 11, 29, 10, 0))
        val l2Calls = AtomicInteger(0)
        val mainCalls = AtomicInteger(0)
        val l2Model = BoundedStubModelClient { _, _ ->
            l2Calls.incrementAndGet()
            UIMessage.assistant("""{"has_substantial_delta":true,"title":"L2","summary":"L2","delivery_text":"L2","score":22}""")
        }
        val mainModel = BoundedStubModelClient { _, _ ->
            mainCalls.incrementAndGet()
            UIMessage.assistant(
                """{"has_substantial_delta":true,"title":"交付日期变更","summary":"项目方改到 12 月 5 日","delivery_text":"收到项目方新邮件：交付日期已从 12 月 1 日调整为 12 月 5 日。","score":18,"resolves_loop":true}"""
            ).copy(usage = TokenUsage(promptTokens = 140, completionTokens = 60, totalTokens = 200))
        }
        val engine = ProactiveEngine(
            l1Filter = L1DeterministicFilter(persistenceFile = File(dir, "proactive/l1-filter.json")),
            l2Judge = CloudProactiveL2Judge(l2Model),
            restraintGate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(zoneId = shanghai),
                budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
                persistenceFile = File(dir, "proactive/restraint-gate.json"),
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
            ),
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = mainModel,
            masterSecretOverride = "hb-mailwatch-secret",
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
            publicL2ModelClient = l2Model,
        )
        val connector = RecordingConnector(ChannelKind.FEISHU)
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        try {
            kernel.registerConnector(connector)
            kernel.ownerBinding.bindOwnerDirectly(ChannelKind.FEISHU.wireName, "owner-feishu")
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }

            // Pair Mac with mailWatch consent
            val macPair = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "macos", "Mac mini") as CloudGatewayState.PairResult.Success
            val macDevice = kernel.gatewayState.findDeviceById(macPair.deviceId)!!
            assertTrue(
                kernel.gatewayState.deviceToolMailbox.updateCapabilities(
                    macDevice,
                    DeviceCapabilitiesRequest(
                        protocol = "device-tool/1",
                        appVersion = "1.0",
                        platform = "macos",
                        tools = listOf("local_mail_search", "local_mail_read", "local_mail_delta"),
                        consent = mapOf("mailRead" to true, "mailWatch" to true),
                        accountBinding = "alice@gmail.com",
                    ),
                ).isSuccess
            )

            // Foreground device_tool_invoke MUST reject local_mail_delta
            val directAttempt = kernel.deviceToolExecutor.execute(
                buildJsonObject {
                    put("device", macDevice.id)
                    put("tool", "local_mail_delta")
                    put("args", buildJsonObject { put("watchRef", "w1") })
                }
            )
            assertEquals("device_tool_forbidden", directAttempt["error"]?.jsonPrimitive?.content)

            val convId = "conv-mail-private"
            kernel.orchestrationStore.dialogue.append(
                DialogueEvent(id = "evt-mail-q", kind = DialogueEventKinds.USER_MESSAGE, role = "user", text = "帮我盯着项目方改交付日期的邮件", topicId = "tm1", conversationId = convId)
            )
            val (watch, _) = kernel.orchestrationStore.openLoops.createMailWatch(
                ownerId = macDevice.id,
                conversationId = convId,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-mail-q",
                anchorPreview = "帮我盯着项目方改交付日期的邮件",
                pairedDeviceId = macDevice.id,
                accountBinding = "alice@gmail.com",
                filter = MailWatchFilter(from = "pm@vendor.com", keywords = listOf("交付"), summary = "项目方交付日期来信"),
                initialHistoryId = "1000",
                durationHours = 72,
                nowMs = now.get(),
            )

            // Page 1: returns nextPageToken="page-2" and no matching items -> MUST NOT advance stableHistoryId!
            val poller1 = async(Dispatchers.Default) {
                val calls = kernel.gatewayState.deviceToolMailbox.pollCalls(macDevice, waitSeconds = 5)
                assertEquals(1, calls.size)
                assertEquals("local_mail_delta", calls.single().tool)
                assertEquals("1000", calls.single().args["startHistoryId"]?.jsonPrimitive?.content)
                kernel.gatewayState.deviceToolMailbox.submitResult(
                    macDevice,
                    calls.single().callId,
                    DeviceCallResultRequest(
                        status = "ok",
                        result = buildJsonObject {
                            put("watchRef", watch.id)
                            put("historyId", "1050")
                            put("nextPageToken", "page-2")
                            put("items", buildJsonArray { })
                            put("gapDetected", false)
                        },
                    ),
                )
            }
            delay(50)
            val tickPage1 = kernel.runHeartbeatDigTick(now.get())
            poller1.await()
            assertIs<HeartbeatTickOutcome.NoDeltaSilent>(tickPage1)
            val watchAfterPage1 = kernel.orchestrationStore.openLoops.getMailWatch(watch.id)!!
            assertEquals("1000", watchAfterPage1.stableHistoryId, "Mid-pagination must NEVER advance stableHistoryId")
            assertEquals("page-2", watchAfterPage1.pendingNextPageToken)
            assertEquals("1050", watchAfterPage1.pendingHighWaterHistoryId)

            // Page 2: returns continuation="page-2", final page (nextPageToken=null) with 1 match & gapDetected=true
            now.addAndGet(35 * 60_000L)
            val poller2 = async(Dispatchers.Default) {
                val calls = kernel.gatewayState.deviceToolMailbox.pollCalls(macDevice, waitSeconds = 5)
                assertEquals(1, calls.size)
                assertEquals("page-2", calls.single().args["continuation"]?.jsonPrimitive?.content)
                kernel.gatewayState.deviceToolMailbox.submitResult(
                    macDevice,
                    calls.single().callId,
                    DeviceCallResultRequest(
                        status = "ok",
                        result = buildJsonObject {
                            put("watchRef", watch.id)
                            put("historyId", "1050")
                            put("gapDetected", true)
                            put("gapFromMs", now.get() - 8 * 86_400_000L)
                            put("gapToMs", now.get() - 7 * 86_400_000L)
                            put(
                                "items",
                                buildJsonArray {
                                    add(
                                        buildJsonObject {
                                            put("mailRef", "msg-new-99")
                                            put("threadId", "thr-99")
                                            put("from", "pm@vendor.com")
                                            put("subject", "交付日期变更")
                                            put("date", "2026-11-29 10:30")
                                            put("receivedAtMs", now.get() - 60_000L)
                                            put("excerpt", "交付日期已从 12 月 1 日改到 12 月 5 日")
                                            put("changeType", "messageAdded")
                                            put("rediscoveredAfterGap", true)
                                        }
                                    )
                                },
                            )
                        },
                    ),
                )
            }
            delay(50)
            val tickPage2 = kernel.runHeartbeatDigTick(now.get())
            poller2.await()
            val pubMail = assertIs<HeartbeatTickOutcome.Published>(tickPage2)
            assertTrue(pubMail.isPrivate)

            // Final page advanced stableHistoryId and recorded gapDetected
            val watchAfterPage2 = kernel.orchestrationStore.openLoops.getMailWatch(watch.id)!!
            assertEquals("1050", watchAfterPage2.stableHistoryId)
            assertNull(watchAfterPage2.pendingNextPageToken)
            assertTrue(watchAfterPage2.gapDetected)
            assertEquals(now.get(), watchAfterPage2.lastFullCheckAtMs)

            // Verify private event is in originating logical private conversation with replyTo and gap notice
            val storedEvent = kernel.orchestrationStore.dialogue.findEvent(pubMail.eventId)!!
            assertTrue(storedEvent.privateAudienceOnly)
            assertEquals(convId, storedEvent.conversationId)
            assertEquals("evt-mail-q", storedEvent.replyTo?.eventId)
            assertTrue(storedEvent.text.contains("重扫"))

            // Verify ZERO private leakage across L2, IM, APNs, morning buffer, and memoryStore!
            assertEquals(0, l2Calls.get(), "Private mail must NEVER be sent to independent L2 model")
            assertEquals(1, mainCalls.get(), "Private mail must go only to authorized main model")
            assertEquals(0, connector.sent.size, "Private mail must NEVER leak to IM connectors")
            assertEquals(0, capturedPushes.size, "Private mail must NEVER leak to APNs lock-screen previews")
            assertTrue(kernel.proactiveEngine.restraintGate.peekBufferedPulseItems().isEmpty(), "Private mail must NEVER enter morning briefing buffer")
            assertTrue(kernel.memoryStore.listMemories(includeArchived = true).isEmpty(), "Private mail must NEVER enter memory_write")

            // Verify explicit mailWatch respects 20-item cap and refuses to evict existing loops
            for (i in 1..OpenLoopStore.MAX_ACTIVE_OR_OBSERVING_LOOPS) {
                kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                    ownerId = macDevice.id,
                    conversationId = convId,
                    originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    anchorEventId = "evt-mail-q",
                    anchorPreview = "item $i",
                    questionSummary = "item $i",
                    answerSummary = "none",
                    intent = "cap",
                    completeness = 2,
                    stakes = 3,
                    searchQuery = "q$i",
                    nowMs = now.get(),
                )
            }
            var capRejected = false
            try {
                kernel.orchestrationStore.openLoops.createMailWatch(
                    ownerId = macDevice.id,
                    conversationId = convId,
                    originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    anchorEventId = "evt-mail-q",
                    anchorPreview = "overflow",
                    pairedDeviceId = macDevice.id,
                    accountBinding = "alice@gmail.com",
                    filter = MailWatchFilter(from = "x@y.com", summary = "overflow"),
                    initialHistoryId = "1050",
                    nowMs = now.get(),
                )
            } catch (e: IllegalStateException) {
                capRejected = e.message?.contains("open_loop_limit_reached") == true
            }
            assertTrue(capRejected, "Explicit mailWatch at 20-loop cap must prompt owner instead of silently evicting")
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }
}
