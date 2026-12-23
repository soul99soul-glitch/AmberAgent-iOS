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
import app.amber.cloud.orchestration.CloudOrchestrationStore
import app.amber.cloud.orchestration.DialogueInput
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.DIALOGUE_FEATURE_REPLY_REF_V1
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.orchestration.DialoguePage
import app.amber.cloud.orchestration.DialogueReplyRefInput
import app.amber.cloud.orchestration.MailDeltaCandidateItem
import app.amber.cloud.orchestration.MailWatchFilter
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.OpenLoopStore
import app.amber.cloud.orchestration.RouterBrain
import app.amber.cloud.orchestration.RouterDecision
import app.amber.cloud.proactive.CloudProactiveL2Judge
import app.amber.cloud.proactive.CloudTokenBudgetExecutor
import app.amber.cloud.proactive.HeartbeatConfig
import app.amber.cloud.proactive.HeartbeatDigOrchestrator
import app.amber.cloud.proactive.OpenLoopScoreDto
import app.amber.cloud.proactive.OpenLoopScorer
import app.amber.cloud.proactive.OpenLoopTurnAnchor
import app.amber.cloud.tasks.CloudSearch
import app.amber.cloud.tasks.PublicHttp
import app.amber.core.model.ConversationMemoryMode
import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import app.amber.cloud.proactive.HeartbeatTickOutcome
import app.amber.cloud.proactive.InterruptionBudgetConfig
import app.amber.cloud.proactive.L1DeterministicFilter
import app.amber.cloud.proactive.ProactiveEngine
import app.amber.cloud.proactive.ProactiveRestraintGate
import app.amber.cloud.proactive.PublicEvidenceFetchResult
import app.amber.cloud.proactive.QuietHoursConfig
import app.amber.cloud.proactive.RestraintVerdict
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.delete
import io.ktor.client.request.header
import io.ktor.client.request.patch
import io.ktor.client.request.post
import io.ktor.client.request.put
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
        override var mailDestination: String = "openai https://mail-model.invalid/v1",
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

    private suspend fun seedPublicDig(kernel: CloudAgentKernel, nowMs: Long): OpenLoopRecord {
        kernel.proactiveEngine.restraintGate.updateConfig(heartbeatIntervalMinutes = 60, nowEpochMs = nowMs)
        kernel.conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))
        val dialogue = kernel.orchestrationStore.dialogue
        val anchor = DialogueEvent(
            id = "public-dig-anchor",
            kind = DialogueEventKinds.USER_MESSAGE,
            role = "user",
            text = "原对话占位",
            topicId = "public-dig-topic",
            conversationId = PRIMARY_CONVERSATION_ID.toString(),
        )
        assertTrue(dialogue.append(anchor))
        return assertNotNull(
            kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = "owner",
                conversationId = PRIMARY_CONVERSATION_ID.toString(),
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = anchor.id,
                anchorPreview = anchor.text,
                questionSummary = "原问题摘要占位",
                answerSummary = "此前回答摘要占位",
                intent = "public_followup",
                completeness = 3,
                stakes = 2,
                searchQuery = "公开检索词占位",
                sourceHeadSeq = assertNotNull(dialogue.findEvent(anchor.id)).seq,
                nowMs = nowMs,
            )
        )
    }

    @Test
    fun recallWithoutKeywordSurvivesScoringAndCuesRankCandidates() = runBlocking {
        val dir = Files.createTempDirectory("heartbeat-recall").toFile()
        val now = epochMsAt(2026, 12, 5, 10, 0)
        val kernel = CloudAgentKernel(dir, BoundedStubModelClient { _, _ -> error("unexpected call") },
            masterSecretOverride = "recall", clockMs = { now })
        try {
            val gate = kernel.proactiveEngine.restraintGate
            gate.updateConfig(heartbeatIntervalMinutes = 30, nowEpochMs = now)
            val loops = kernel.orchestrationStore.openLoops
            val scorer = OpenLoopScorer(loops, gate, kernel.proactiveWakeupStore, { ConversationMemoryMode.ENABLED }, { now })
            val anchor = OpenLoopTurnAnchor("owner", "conv", DEFAULT_CLOUD_ORIGIN_LEDGER_ID, "song", 0, null)
            val question = "北宋的年号我只能背出前两个"
            val answer = "我也只背出两个"
            val prepared = assertNotNull(scorer.prepare(anchor, question, answer))
            scorer.apply(prepared, OpenLoopScoreDto(intent = OpenLoopStore.INTENT_RECALL_GAP,
                completeness = 3, searchQuery = "北宋年号"), question, answer, "conv")
            val recall = loops.listLoops().single()
            assertEquals(OpenLoopStore.INTENT_RECALL_GAP, recall.details.intent)
            repeat(3) { i ->
                loops.createOrUpdateLatentLoop("owner", "conv", DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    "other-$i", "新话题 $i", "新话题 $i", "", "public_followup", 3, 2, nowMs = now + i + 1)
            }
            val next = assertNotNull(scorer.prepare(anchor.copy(eventId = "followup"), "我还是想不起来", answer))
            assertEquals(3, next.candidates.size)
            assertEquals(recall.id, next.candidates.first().id)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun heartbeatJudgeReceivesThreeBoundedSearchSummaries() = runBlocking {
        val dir = Files.createTempDirectory("heartbeat-search").toFile()
        val now = epochMsAt(2026, 12, 5, 10, 0)
        val prompts = mutableListOf<String>()
        val model = BoundedStubModelClient { messages, _ ->
            prompts += messages.last().toText()
            UIMessage.assistant("""{"has_substantial_delta":false}""")
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "search", clockMs = { now })
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        try {
            seedPublicDig(kernel, now)
            val origin = "http://127.0.0.1:${server.address.port}"
            val hits = (1..3).joinToString(",") { i ->
                """{"title":"标题$i","url":"$origin/page$i","publishedDate":"2026-12-0$i","summary":"摘要$i${"长".repeat(2000)}"}"""
            }
            val requests = CopyOnWriteArrayList<String>()
            server.createContext("/") { exchange ->
                val path = exchange.requestURI.path
                requests += path
                val bytes = (if (path == "/search") """{"results":[$hits]}""" else "首条网页正文").toByteArray()
                exchange.sendResponseHeaders(200, bytes.size.toLong())
                exchange.responseBody.use { it.write(bytes) }
            }
            server.start()
            val http = PublicHttp(origin)
            val search = CloudSearch(http, kernel.vault, listOf("exa"), endpoints = mapOf("exa" to "$origin/search"),
                credentialLookup = { "fixture" })
            val dig = HeartbeatDigOrchestrator(
                kernel.orchestrationStore.openLoops, kernel.proactiveEngine.restraintGate,
                kernel.proactiveRunHistoryStore, kernel.gatewayState.deviceToolMailbox, { emptyList() }, { model to model },
                searchProvider = { search }, publicHttp = http, memoryModeProvider = { ConversationMemoryMode.ENABLED },
                onPublishedProjection = { _, _, _, _, _ -> }, clockMs = { now },
            )
            assertIs<HeartbeatTickOutcome.NoDeltaSilent>(dig.runTick())
            assertEquals(listOf("/search", "/page1"), requests.toList())
            val evidence = prompts.single().substringAfter("<untrusted_evidence>").substringBefore("</untrusted_evidence>").trim()
            assertTrue(evidence.length <= 1500)
            assertTrue("exa" in evidence)
            val rows = json.parseToJsonElement(evidence).jsonObject.getValue("evidence").jsonArray
            assertEquals(3, rows.size)
            rows.forEachIndexed { index, row ->
                val fields = row.jsonObject
                assertEquals("$origin/page${index + 1}", fields.getValue("url").jsonPrimitive.content)
                assertEquals("127.0.0.1", fields.getValue("publisher").jsonPrimitive.content)
                assertEquals(now.toString(), fields.getValue("fetchedAtMs").jsonPrimitive.content)
                assertEquals(if (index == 0) "首条网页正文" else "", fields.getValue("text").jsonPrimitive.content)
                assertEquals(if (index == 0) "excerpt" else "search_snippet", fields.getValue("access").jsonPrimitive.content)
            }
            for (i in 1..3) {
                for (field in listOf("标题$i", "$origin/page$i", "2026-12-0$i", "摘要$i")) {
                    assertTrue(field in evidence, "missing $field")
                }
            }
        } finally {
            server.stop(0)
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun commonChineseFitsHeartbeatBudgetAndSettlesActualUsage() = runBlocking {
        val gate = ProactiveRestraintGate(quietHours = QuietHoursConfig(enabled = false),
            heartbeatSeed = HeartbeatConfig(intervalMinutes = 30, maxTokensPerDay = 1000))
        val model = BoundedStubModelClient { _, _ ->
            UIMessage.assistant("结果").copy(usage = TokenUsage(promptTokens = 350, completionTokens = 10, totalTokens = 360))
        }
        val messages = listOf(UIMessage.user("公告核验".repeat(125)))
        assertNotNull(CloudTokenBudgetExecutor.executeBounded(model, gate, messages, 128, 1L))
        assertEquals(360, gate.statusSnapshot(1L).heartbeatTokensUsedToday)
        assertNull(CloudTokenBudgetExecutor.executeBounded(model, gate, messages, 128, 1L))
        assertEquals(1, model.callCount.get())
    }

    @Test
    fun `public dig without L2 uses bounded main model with public evidence only`() = runBlocking {
        val dir = Files.createTempDirectory("public-dig-main").toFile()
        val nowMs = epochMsAt(2026, 12, 5, 10, 0)
        val userPrompts = CopyOnWriteArrayList<String>()
        val model = BoundedStubModelClient { messages, _ ->
            userPrompts.add(messages.last().toText())
            UIMessage.assistant(
                """{"has_substantial_delta":true,"delivery_text":"公开公告确认 2.1 版已发布","score":16}"""
            ).copy(usage = TokenUsage(promptTokens = 140, completionTokens = 60, totalTokens = 200))
        }
        val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "public-dig-main", clockMs = { nowMs })
        try {
            seedPublicDig(kernel, nowMs)
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                PublicEvidenceFetchResult(
                    sourceLabel = "公开公告",
                    sourceUrl = "https://example.org/releases/2.1",
                    factId = "release",
                    factVersion = "2.1",
                    normalizedText = "公开公告确认 2.1 版已发布",
                    rawSnippet = "公开公告确认 2.1 版已发布",
                )
            }
            val published = assertIs<HeartbeatTickOutcome.Published>(kernel.runHeartbeatDigTick(nowMs))
            assertEquals(listOf(384), model.recordedMaxTokens)
            assertEquals(1, model.callCount.get())
            val prompt = userPrompts.single()
            assertFalse("原问题摘要占位" in prompt || "此前回答摘要占位" in prompt || "原对话占位" in prompt)
            val publicJson = prompt.removePrefix("<untrusted_evidence>\n").removeSuffix("\n</untrusted_evidence>")
            val row = json.parseToJsonElement(publicJson).jsonObject.getValue("evidence").jsonArray.single().jsonObject
            assertEquals("https://example.org/releases/2.1", row.getValue("url").jsonPrimitive.content)
            assertEquals("公开公告确认 2.1 版已发布", row.getValue("snippet").jsonPrimitive.content)
            assertEquals("公开公告", kernel.orchestrationStore.dialogue.findEvent(published.eventId)?.proactive?.title)
            val budget = kernel.proactiveEngine.restraintGate.statusSnapshot(nowMs)
            assertEquals(1, budget.heartbeatDigsToday)
            assertEquals(200, budget.heartbeatTokensUsedToday)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `public dig without L2 skips unbounded or deployment-disabled main model before fetching`() = runBlocking {
        val nowMs = epochMsAt(2026, 12, 5, 10, 0)
        suspend fun verifySkipped(kernel: CloudAgentKernel, supportsBoundedOutput: Boolean) {
            try {
                assertEquals(supportsBoundedOutput, kernel.modelClient.supportsBoundedOutput)
                assertNull(kernel.publicL2ModelClient)
                val loop = seedPublicDig(kernel, nowMs)
                kernel.heartbeatDigOrchestrator.publicFetcherOverride = { error("No eligible judge, no fetch") }
                val skipped = assertIs<HeartbeatTickOutcome.Skipped>(kernel.runHeartbeatDigTick(nowMs))
                assertEquals("no_due_loop", skipped.reason)
                assertEquals(0, kernel.orchestrationStore.openLoops.getLoop(loop.id)?.attempts)
                val budget = kernel.proactiveEngine.restraintGate.statusSnapshot(nowMs)
                assertEquals(0, budget.heartbeatDigsToday)
                assertEquals(0, budget.heartbeatTokensUsedToday)
            } finally {
                closeKernel(kernel)
                kernel.dataDir.deleteRecursively()
            }
        }
        val unboundedDir = Files.createTempDirectory("public-dig-main-unbounded").toFile()
        val unbounded = CloudModelClient { _, _ -> error("Unbounded model must not be called") }
        verifySkipped(CloudAgentKernel(unboundedDir, unbounded, masterSecretOverride = "unbounded", clockMs = { nowMs }), false)

        val disabledDir = Files.createTempDirectory("public-dig-main-disabled").toFile()
        val disabled = loadConfiguredDaemon(
            disabledDir,
            env = mapOf(
                "AMBER_MASTER_KEY" to "public-dig-main-disabled",
                "AMBER_MODEL_PROVIDER" to "openai",
                "AMBER_MODEL_API_KEY" to "local-provider-stub-key",
                "PROACTIVE_PUBLIC_DIG_USE_MAIN_MODEL" to "false",
            ),
        )
        verifySkipped(disabled.kernel, true)
    }

    @Test
    fun `watch provisioning binds real user anchor device baseline and original audience`() = runBlocking {
        val dir = Files.createTempDirectory("watch-provisioning").toFile()
        val kernel = CloudAgentKernel(dataDir = dir, modelClient = BoundedStubModelClient { _, _ -> UIMessage.assistant("{}") },
            masterSecretOverride = "test-watch-provisioning")
        try {
            val state = kernel.gatewayState
            fun pair(platform: String) = state.pairDevice(state.issuePairingTicket(), platform, platform) as CloudGatewayState.PairResult.Success
            val owner = pair("ios")
            val other = pair("ios")
            val mac = pair("macos")
            val capabilities = DeviceCapabilitiesRequest(protocol = "device-tool/1", platform = "macos",
                tools = listOf("local_mail_delta"), consent = mapOf("mailWatch" to true), accountBinding = "sample@example.test", mailModelDestination = kernel.modelClient.mailDestination)
            kernel.orchestrationStore.dialogue.append(DialogueEvent(id = "watch-anchor", kind = DialogueEventKinds.USER_MESSAGE,
                role = "user", topicId = "watch-topic", conversationId = "watch-chat", text = "等确认邮件"))
            testApplication {
                application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }
                suspend fun create(anchor: String = "watch-anchor", suppliedCursor: Boolean = false) =
                    client.post("/v2/proactive/mail-watches") {
                        bearerAuth(owner.token)
                        contentType(ContentType.Application.Json)
                        setBody(buildJsonObject {
                            put("conversationId", "watch-chat")
                            put("anchorEventId", anchor)
                            put("anchorPreview", "untrusted preview")
                            put("pairedDeviceId", mac.deviceId)
                            put("accountBinding", "sample@example.test")
                            put("filter", buildJsonObject { put("subject", "release") })
                            if (suppliedCursor) put("initialHistoryId", "123")
                        }.toString())
                    }
                assertEquals(403, create().status.value)
                state.deviceToolMailbox.updateCapabilities(state.findDeviceById(mac.deviceId)!!, capabilities).getOrThrow()
                assertEquals(404, create("missing").status.value)
                assertEquals(400, create(suppliedCursor = true).status.value)
                assertEquals(201, create().status.value)
                val watch = kernel.orchestrationStore.openLoops.listMailWatches().single()
                assertNull(watch.stableHistoryId)
                assertEquals("等确认邮件", kernel.orchestrationStore.openLoops.getLoop(requireNotNull(watch.loopId))?.anchorPreview)
                val summary = json.parseToJsonElement(client.get("/v2/proactive/summary") { bearerAuth(other.token) }.bodyAsText())
                assertTrue(summary.jsonObject.getValue("mailWatches").jsonArray.isEmpty())
                assertEquals(404, client.delete("/v2/proactive/mail-watches/${watch.id}") { bearerAuth(other.token) }.status.value)
                assertEquals(200, client.delete("/v2/proactive/mail-watches/${watch.id}") { bearerAuth(owner.token) }.status.value)
                assertEquals(201, create().status.value)
                val armed = kernel.orchestrationStore.openLoops.listMailWatches(includeInactive = false).single()
                for (binding in listOf("other@example.test", "sample@example.test")) {
                    assertEquals(200, client.put("/v2/devices/self/capabilities") {
                        bearerAuth(mac.token)
                        contentType(ContentType.Application.Json)
                        setBody(json.encodeToString(DeviceCapabilitiesRequest.serializer(), capabilities.copy(accountBinding = binding)))
                    }.status.value)
                }
                assertEquals("revoked", kernel.orchestrationStore.openLoops.getMailWatch(armed.id)?.status)
            }
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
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
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 0),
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

                // 1. Explicitly disabled seed stays disabled until a valid PATCH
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
                    """{"heartbeatIntervalMinutes":30,"heartbeat_interval_minutes":"bad"}""",
                    """{"heartbeatIntervalMinutes":30,"quietHoursEnabled":null}""",
                    """{"heartbeatIntervalMinutes":30,"quietHoursStart":"23:00:30"}""",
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
    fun `completed native turn shares one extraction and preserves commitments when optional budget is exhausted`() = runBlocking {
        val now = epochMsAt(2026, 11, 29, 10, 0)
        suspend fun exercise(tokenBudget: Int, failProvider: Boolean = false, commitmentsEnabled: Boolean = true) {
            val dir = Files.createTempDirectory("native-combined-extraction").toFile()
            val tagCalls = AtomicInteger()
            val model = BoundedStubModelClient { messages, _ ->
                val prompt = messages.first().toText()
                if (prompt.contains("对话标签提取器")) {
                    tagCalls.incrementAndGet()
                    UIMessage.assistant("""{"tags":[]}""")
                } else {
                    if (failProvider) error("provider rejected the dispatched request")
                    UIMessage.assistant(
                        """{
                            "commitments":[{"text":"提交差旅报销单","due_at":"2026-11-30T10:00:00+08:00","confidence":0.98,"explicit_reminder":true}],
                            "openLoop":{"question_summary":"北站检修日期","answer_summary":"公告未确认","completeness":3,"stakes":2,"search_query":"北站检修公告"}
                        }""".trimIndent()
                    ).copy(usage = TokenUsage(promptTokens = 100, completionTokens = 20, totalTokens = 120))
                }
            }
            val kernel = CloudAgentKernel(dir, model, masterSecretOverride = "test-shared-extraction", timezone = shanghai, clockMs = { now })
            try {
                kernel.proactiveEngine.restraintGate.updateConfig(
                    commitmentExtractionEnabled = commitmentsEnabled, heartbeatIntervalMinutes = 30, heartbeatMaxTokensPerDay = tokenBudget,
                    quietHoursEnabled = false, nowEpochMs = now,
                )
                kernel.router.brain = RouterBrain { RouterDecision(reply = "报销事项已收到。暂时未查到北站的检修公告。") }
                val state = kernel.gatewayState
                val pair = state.pairDevice(state.issuePairingTicket(), "ios", "phone") as CloudGatewayState.PairResult.Success
                val owner = assertNotNull(state.findDeviceById(pair.deviceId))
                val question = if (commitmentsEnabled) "明天提醒我提交差旅报销单。另外，北站检修日期公布了吗？" else "北站检修日期公布了吗？"
                if (!commitmentsEnabled) {
                    kernel.proactiveWakeupStore.createExtractedCommitment(
                        "已有事项", now + 3_600_000, true, PRIMARY_CONVERSATION_ID.toString(), now,
                    )
                }
                val receipt = kernel.nativeDialogue.submit(owner, "two-topics", question, conversationId = "station-followup")
                withTimeout(5_000) {
                    while (!kernel.orchestrationStore.dialogue.isConsumed(receipt.eventId)) delay(10)
                    kernel.router.awaitIdle()
                    kernel.commitmentExtractor.awaitIdle()
                    kernel.conversationTagger.awaitIdle()
                }

                val expectsCombined = tokenBudget > 1
                val bounded = model.recordedMaxTokens.size
                assertEquals(if (expectsCombined) 1 else 0, bounded)
                assertEquals(if (expectsCombined) 0 else 1, model.callCount.get() - bounded - tagCalls.get())
                assertEquals(1, kernel.commitmentExtractor.dailyCallsUsed(now))
                val titles = kernel.proactiveWakeupStore.listPending().map { it.title }
                val expectedTitles = when {
                    !commitmentsEnabled -> listOf("已有事项")
                    failProvider -> emptyList()
                    else -> listOf("提交差旅报销单")
                }
                assertEquals(expectedTitles, titles)
                val loops = kernel.orchestrationStore.openLoops.listLoops(conversationId = "station-followup")
                if (expectsCombined && !failProvider) {
                    assertEquals(receipt.eventId, loops.single().anchorEventId)
                    assertEquals("北站检修日期", loops.single().details.questionSummary)
                    assertEquals(120, kernel.proactiveEngine.restraintGate.statusSnapshot(now).heartbeatTokensUsedToday)
                } else {
                    assertTrue(loops.isEmpty())
                }
            } finally {
                kernel.nativeDialogue.closeAndJoin()
                kernel.commitmentExtractor.closeAndJoin()
                kernel.conversationTagger.closeAndJoin()
                closeKernel(kernel)
                dir.deleteRecursively()
            }
        }
        exercise(tokenBudget = 60_000)
        exercise(tokenBudget = 1)
        exercise(tokenBudget = 60_000, failProvider = true)
        exercise(tokenBudget = 60_000, commitmentsEnabled = false)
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
                """{"has_substantial_delta":true,"title":"版本已发布","summary":"v2.1 已正式发布","voiceMessage":"等到啦，新版出了。","delivery_text":"查到 v2.1 已于今天上午正式发布，出处：https://example.org/release","score":22,"resolves_loop":true}"""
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
            publicL2ModelClient = model,
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
        )
        try {
            val ios = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "iPhone") as CloudGatewayState.PairResult.Success
            kernel.conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))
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
            val projectedId = kotlin.uuid.Uuid.parse(
                java.util.UUID.nameUUIDFromBytes("logical-conversation:$convId".toByteArray()).toString()
            )
            assertTrue(kernel.conversationStorage.loadConversation(projectedId)!!.messageNodes.any {
                it.currentMessage.toText().contains("v2.1 已于今天上午正式发布")
            })
            assertTrue(kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)!!.messageNodes.isEmpty())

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
                assertEquals("等到啦，新版出了。", proactiveEv.voiceMessage?.transcript)
                assertEquals(60, proactiveEv.voiceMessage?.maxDurationSeconds)
                assertEquals("voice-msg-v1", proactiveEv.voiceMessage?.version)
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
            kernel.nativeDialogue.closeAndJoin()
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
            publicL2ModelClient = model,
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
        )
        try {
            kernel.conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))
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
            val admittedResolution = DialogueInput(
                id = "u-resolve", deviceId = "owner", requestId = "resolve", kind = "message",
                text = "我看到了，已经解决了，不用再查", topicId = "t2", conversationId = convA,
            )
            kernel.orchestrationStore.dialogue.accept(admittedResolution, "resolve")
            kernel.orchestrationStore.dialogue.accept(
                admittedResolution.copy(id = "u-later", requestId = "new-topic", text = "明天的天气？"), "new-topic",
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
            val admittedB = DialogueInput(
                id = "u-topic-b", deviceId = "owner", requestId = "dinner", kind = "message",
                text = "晚饭吃什么好？", topicId = "t3", conversationId = convA,
            )
            kernel.orchestrationStore.dialogue.accept(
                admittedB.copy(
                    id = "u-private-stop",
                    requestId = "private-stop",
                    text = "私人查询不用再查",
                    privateAudienceOnly = true,
                ),
                "private-stop",
            )
            kernel.orchestrationStore.dialogue.accept(admittedB, "dinner")
            releaseFetch2.complete(Unit)
            val outcome2 = job2.await()
            assertIs<HeartbeatTickOutcome.DeferredForNewConversation>(outcome2)
            assertEquals(fetchBefore2 + 1, fetchCount.get())
            assertEquals(1, kernel.orchestrationStore.openLoops.listPendingEvidence(loopUnrelated.id, now.get()).size)

            now.addAndGet(35 * 60_000L)
            assertIs<HeartbeatTickOutcome.DeferredForNewConversation>(kernel.runHeartbeatDigTick(now.get()))
            kernel.orchestrationStore.dialogue.routerResult(admittedB, listOf("晚餐可以选面条"))
            // The next eligible tick after the unrelated turn finishes uses the preserved evidence.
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
        var whileJudging: suspend () -> Unit = {}
        val mainModel = BoundedStubModelClient { messages, _ ->
            whileJudging()
            assertFalse(messages.last().toText().contains("old-unconfirmed"))
            if (mainCalls.incrementAndGet() == 1) error("temporary provider failure")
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
            val grant = DeviceCapabilitiesRequest(protocol = "device-tool/1", appVersion = "1.0", platform = "macos",
                tools = listOf("local_mail_search", "local_mail_read", "local_mail_delta"),
                consent = mapOf("mailRead" to true, "mailWatch" to true), accountBinding = "alice@gmail.com",
                mailModelDestination = mainModel.mailDestination)
            kernel.gatewayState.deviceToolMailbox.updateCapabilities(macDevice, grant).getOrThrow()

            // Foreground device_tool_invoke MUST reject local_mail_delta
            val directAttempt = kernel.deviceToolExecutor.execute(
                buildJsonObject {
                    put("device", macDevice.id)
                    put("tool", "local_mail_delta")
                    put("args", buildJsonObject { put("watchRef", "w1") })
                }
            )
            assertEquals("device_tool_forbidden", directAttempt["error"]?.jsonPrimitive?.content)

            kernel.conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))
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

            mainModel.mailDestination = "openai https://reconfirmed-mail-model.invalid/v1"
            kernel.gatewayState.deviceToolMailbox.pollCalls(macDevice, 0)
            val blocked = assertIs<HeartbeatTickOutcome.MailWatchWaiting>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals("mail_destination_unconfirmed", blocked.status)
            assertEquals(0, mainCalls.get())
            assertTrue(kernel.gatewayState.deviceToolMailbox.pollCalls(macDevice, 0).isEmpty())
            kernel.gatewayState.deviceToolMailbox.updateCapabilities(macDevice, grant.copy(mailModelDestination = mainModel.mailDestination)).getOrThrow()
            now.addAndGet(35 * 60_000L)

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
                            put("items", buildJsonArray {
                                add(buildJsonObject {
                                    put("mailRef", "only-label-changed")
                                    put("changeType", "labelsAdded")
                                })
                            })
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
                            put("historyId", "1090")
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
                                            put("rediscoveredAfterGap", false)
                                        }
                                    )
                                    add(buildJsonObject {
                                        put("mailRef", "old-unconfirmed")
                                        put("changeType", "messageAdded")
                                        put("rediscoveredAfterGap", true)
                                    })
                                },
                            )
                        },
                    ),
                )
            }
            delay(50)
            val tickPage2 = kernel.runHeartbeatDigTick(now.get())
            poller2.await()
            assertEquals("mail_judge_unavailable", assertIs<HeartbeatTickOutcome.NoDeltaSilent>(tickPage2).reason)
            val completedAt = now.get()
            CloudOrchestrationStore(kernel.orchestrationStore.dataDir).use { reopened ->
                val saved = assertNotNull(reopened.openLoops.getMailWatch(watch.id))
                assertEquals("1090", saved.stableHistoryId)
                assertEquals(listOf("msg-new-99"), saved.pendingCandidates.map { it.mailRef })
            }
            val digsUsed = engine.restraintGate.statusSnapshot(now.get()).heartbeatDigsToday
            val approved = mainModel.mailDestination
            mainModel.mailDestination = "openai https://changed-mail-model.invalid/v1"
            now.addAndGet(35 * 60_000L)
            kernel.gatewayState.deviceToolMailbox.pollCalls(macDevice, 0)
            val waiting = assertIs<HeartbeatTickOutcome.MailWatchWaiting>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals("mail_destination_unconfirmed", waiting.status)
            assertEquals(1, mainCalls.get(), "A changed endpoint may not see pending mail excerpts")
            mainModel.mailDestination = approved
            now.addAndGet(35 * 60_000L)
            kernel.gatewayState.deviceToolMailbox.pollCalls(macDevice, waitSeconds = 0)
            val pubMail = assertIs<HeartbeatTickOutcome.Published>(kernel.runHeartbeatDigTick(now.get()))
            assertTrue(pubMail.isPrivate)
            assertEquals(digsUsed, engine.restraintGate.statusSnapshot(now.get()).heartbeatDigsToday)
            // Final page advanced stableHistoryId and recorded gapDetected
            val watchAfterPage2 = kernel.orchestrationStore.openLoops.getMailWatch(watch.id)!!
            assertEquals("1090", watchAfterPage2.stableHistoryId)
            assertTrue(watchAfterPage2.pendingCandidates.isEmpty())
            assertNull(watchAfterPage2.pendingNextPageToken)
            assertTrue(watchAfterPage2.gapDetected)
            assertEquals(completedAt, watchAfterPage2.lastFullCheckAtMs)

            // Verify private event is in originating logical private conversation with replyTo and gap notice
            val storedEvent = kernel.orchestrationStore.dialogue.findEvent(pubMail.eventId)!!
            assertTrue(storedEvent.privateAudienceOnly)
            assertEquals(convId, storedEvent.conversationId)
            assertEquals("evt-mail-q", storedEvent.replyTo?.eventId)
            assertTrue(storedEvent.text.contains("重扫"))

            // Verify ZERO private leakage across L2, IM, APNs, morning buffer, and memoryStore!
            assertEquals(0, l2Calls.get(), "Private mail must NEVER be sent to independent L2 model")
            assertEquals(2, mainCalls.get(), "One failed judge and its retry must go only to the authorized main model")
            assertEquals(0, connector.sent.size, "Private mail must NEVER leak to IM connectors")
            assertEquals(0, capturedPushes.size, "Private mail must NEVER leak to APNs lock-screen previews")
            assertTrue(kernel.proactiveEngine.restraintGate.peekBufferedPulseItems().isEmpty(), "Private mail must NEVER enter morning briefing buffer")
            assertTrue(kernel.memoryStore.listMemories(includeArchived = true).isEmpty(), "Private mail must NEVER enter memory_write")

            // A consent change while the main model is running invalidates the result and its stored excerpts.
            val (secondWatch, _) = kernel.orchestrationStore.openLoops.createMailWatch(
                ownerId = macDevice.id, conversationId = convId, originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-mail-q", anchorPreview = "跟进下一次变化",
                pairedDeviceId = macDevice.id, accountBinding = watch.accountBinding,
                filter = watch.filter, initialHistoryId = "1090", nowMs = now.get(),
            )
            val store = kernel.orchestrationStore.openLoops
            store.persistMailWatchPage(
                watchId = secondWatch.id, expectedVersion = secondWatch.version,
                candidates = listOf(MailDeltaCandidateItem(mailRef = "msg-after-revocation", excerpt = "合成片段", mailModelDestination = mainModel.mailDestination)),
                configVersion = engine.restraintGate.currentHeartbeatConfigVersion(),
                pageHighWaterHistoryId = "1091", nextPageToken = null, startHistoryIdForBatch = "1090", nowMs = now.get(),
            )
            whileJudging = {
                kernel.gatewayState.deviceToolMailbox.updateCapabilities(
                    macDevice, DeviceCapabilitiesRequest(
                        protocol = "device-tool/1", appVersion = "1.0", platform = "macos",
                        tools = listOf("local_mail_search", "local_mail_read"), consent = mapOf("mailRead" to true),
                        accountBinding = watch.accountBinding,
                        mailModelDestination = mainModel.mailDestination,
                    ),
                ).getOrThrow()
            }
            now.addAndGet(35 * 60_000L)
            kernel.gatewayState.deviceToolMailbox.pollCalls(macDevice, waitSeconds = 0)
            val late = assertIs<HeartbeatTickOutcome.AbortedBeforePublish>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals("config_or_auth_revoked", late.reason)
            assertTrue(store.getMailWatch(secondWatch.id)!!.pendingCandidates.isEmpty())
            assertEquals(1, engine.restraintGate.statusSnapshot(now.get()).heartbeatDeliveriesToday)
            store.revokeMailWatch(secondWatch.id, nowMs = now.get())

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

    @Test
    fun `public open loop surfaces in unscoped page with 72h expiry while mail watch stays scoped even if unflagged`() = runBlocking {
        val dir = Files.createTempDirectory("c1-openloop-audience").toFile()
        val now = AtomicLong(epochMsAt(2026, 12, 5, 10, 0))
        val model = BoundedStubModelClient { _, _ -> UIMessage.assistant("{}") }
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
            masterSecretOverride = "c1-audience-secret",
            publicL2ModelClient = model,
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
        )
        try {
            val owner = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "Owner") as CloudGatewayState.PairResult.Success
            val convPublic = "conv-public-c1"
            val convMail = "conv-mail-c1"
            val convPrivateAnchor = "conv-private-anchor-c1"
            val dialogue = kernel.orchestrationStore.dialogue
            val openLoops = kernel.orchestrationStore.openLoops

            assertTrue(
                dialogue.append(
                    DialogueEvent(
                        id = "evt-pub-anchor",
                        kind = DialogueEventKinds.USER_MESSAGE,
                        role = "user",
                        text = "北宋那几个年号我记不清了",
                        topicId = "t-pub",
                        conversationId = convPublic,
                        ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    )
                )
            )
            assertTrue(
                dialogue.append(
                    DialogueEvent(
                        id = "evt-mail-anchor",
                        kind = DialogueEventKinds.USER_MESSAGE,
                        role = "user",
                        text = "盯着确认邮件",
                        topicId = "t-mail",
                        conversationId = convMail,
                        ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    )
                )
            )
            assertTrue(
                dialogue.append(
                    DialogueEvent(
                        id = "evt-priv-anchor",
                        kind = DialogueEventKinds.USER_MESSAGE,
                        role = "user",
                        text = "私有锚点问题",
                        topicId = "t-priv",
                        conversationId = convPrivateAnchor,
                        ledgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                        audienceOwnerId = owner.deviceId,
                        privateAudienceOnly = true,
                    )
                )
            )

            // 1. Public OPEN_LOOP (recall_gap) commits with expiresAtMs = commit + 72h and sourceLabel = "帮你补上"
            val pubLoop = openLoops.createOrUpdateLatentLoop(
                ownerId = owner.deviceId,
                conversationId = convPublic,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-pub-anchor",
                anchorPreview = "北宋那几个年号我记不清了",
                questionSummary = "北宋年号",
                answerSummary = "未补全",
                intent = OpenLoopStore.INTENT_RECALL_GAP,
                completeness = 3,
                stakes = 2,
                searchQuery = "北宋年号顺序",
                sourceHeadSeq = dialogue.findEvent("evt-pub-anchor")!!.seq,
                nowMs = now.get(),
            )!!
            val commitAt = now.get()
            val pubOutcome = openLoops.commitProactiveDeliveryInTransaction(
                loopId = pubLoop.id,
                expectedLoopVersion = pubLoop.version,
                expectedSourceHeadSeq = pubLoop.sourceHeadSeq,
                factKey = "fact-pub-1",
                factVersion = "v1",
                payload = app.amber.cloud.orchestration.PendingEvidencePayload(
                    signalId = "sig-pub-c1",
                    title = "北宋年号补上了",
                    deliveryText = "建隆、乾德、开宝……",
                    summary = "北宋年号",
                    sourceLabel = "公开网页",
                    factFingerprint = "fp-pub-1",
                    score = 18,
                    isPrivate = false,
                ),
                evidenceExpiresAtMs = commitAt + 3_600_000L,
                nowMs = commitAt,
                resolveLoopOnPublish = true,
                isExternalStateValid = { true },
                consumeGateOnce = { RestraintVerdict.AllowedToPush(4, 2, silentDelivery = true) },
            )
            val pubCommitted = assertIs<app.amber.cloud.orchestration.OpenLoopCommitOutcome.Published>(pubOutcome)

            // 2. Private MAIL_WATCH commits scoped to owner
            val (_, mailLoop) = openLoops.createMailWatch(
                ownerId = owner.deviceId,
                conversationId = convMail,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-mail-anchor",
                anchorPreview = "盯着确认邮件",
                pairedDeviceId = owner.deviceId,
                accountBinding = "owner@example.test",
                filter = MailWatchFilter(from = "pm@vendor.com", summary = "确认邮件"),
                initialHistoryId = "100",
                nowMs = commitAt,
            )
            val mailOutcome = openLoops.commitProactiveDeliveryInTransaction(
                loopId = mailLoop.id,
                expectedLoopVersion = mailLoop.version,
                expectedSourceHeadSeq = mailLoop.sourceHeadSeq,
                factKey = "fact-mail-1",
                factVersion = "v1",
                payload = app.amber.cloud.orchestration.PendingEvidencePayload(
                    signalId = "sig-mail-c1",
                    title = "确认邮件已到",
                    deliveryText = "收到确认邮件。",
                    summary = "确认邮件",
                    sourceLabel = "邮件跟进",
                    factFingerprint = "fp-mail-1",
                    score = 18,
                    isPrivate = true,
                ),
                evidenceExpiresAtMs = commitAt + 3_600_000L,
                nowMs = commitAt,
                resolveLoopOnPublish = true,
                isExternalStateValid = { true },
                consumeGateOnce = { RestraintVerdict.AllowedToPush(4, 2, silentDelivery = true) },
            )
            val mailCommitted = assertIs<app.amber.cloud.orchestration.OpenLoopCommitOutcome.Published>(mailOutcome)

            // 3. Manually write a malformed privateAudienceOnly=false MAIL_WATCH fixture
            assertTrue(
                dialogue.append(
                    DialogueEvent(
                        id = "proactive:sig-mail-unflagged",
                        kind = DialogueEventKinds.PROACTIVE_MESSAGE,
                        role = "assistant",
                        text = "不应该进全局流的邮件跟进",
                        topicId = "proactive:sig-mail-unflagged",
                        conversationId = convMail,
                        proactive = app.amber.cloud.orchestration.ProactiveEventMeta(
                            signalId = "sig-mail-unflagged",
                            topicKey = "mail:watch:fixture",
                            category = "MAIL_WATCH",
                            title = "异常未标记私有的邮件跟进",
                            silent = true,
                            sourceLabel = "邮件跟进",
                        ),
                        privateAudienceOnly = false,
                    )
                )
            )

            // 4. Loop anchored on a private message cannot be created as a public latent loop
            val privAnchorLoop = openLoops.createOrUpdateLatentLoop(
                ownerId = owner.deviceId,
                conversationId = convPrivateAnchor,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-priv-anchor",
                anchorPreview = "私有锚点问题",
                questionSummary = "私有锚点",
                answerSummary = "未补全",
                intent = "test",
                completeness = 2,
                stakes = 2,
                searchQuery = "public query",
                sourceHeadSeq = dialogue.findEvent("evt-priv-anchor")!!.seq,
                nowMs = commitAt,
            )
            assertNull(privAnchorLoop)

            // Even if a mail watch is anchored on a private message, attempting a public commit is aborted
            val (_, privMailLoop) = openLoops.createMailWatch(
                ownerId = owner.deviceId,
                conversationId = convPrivateAnchor,
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = "evt-priv-anchor",
                anchorPreview = "私有锚点问题",
                pairedDeviceId = owner.deviceId,
                accountBinding = "owner@example.test",
                filter = MailWatchFilter(from = "pm@vendor.com", summary = "私有锚点"),
                initialHistoryId = "101",
                nowMs = commitAt,
            )
            val privAbort = openLoops.commitProactiveDeliveryInTransaction(
                loopId = privMailLoop.id,
                expectedLoopVersion = privMailLoop.version,
                expectedSourceHeadSeq = privMailLoop.sourceHeadSeq,
                factKey = "fact-priv-anchor",
                factVersion = "v1",
                payload = app.amber.cloud.orchestration.PendingEvidencePayload(
                    signalId = "sig-priv-anchor",
                    title = "不应公开",
                    deliveryText = "不应公开",
                    summary = "不应公开",
                    sourceLabel = "公开网页",
                    factFingerprint = "fp-priv-anchor",
                    score = 18,
                    isPrivate = false,
                ),
                evidenceExpiresAtMs = commitAt + 3_600_000L,
                nowMs = commitAt,
                resolveLoopOnPublish = true,
                isExternalStateValid = { true },
                consumeGateOnce = { error("Private anchor must be rejected before consuming the budget") },
            )
            assertEquals("anchor_unavailable", assertIs<app.amber.cloud.orchestration.OpenLoopCommitOutcome.Aborted>(privAbort).reason)

            // Unscoped page (conversationId = null): includes public OPEN_LOOP, excludes BOTH MAIL_WATCH events
            val unscoped = dialogue.page(
                after = 0,
                limit = 100,
                conversationId = null,
                legacyClient = false,
                supportsReplyRef = true,
                viewerDeviceId = owner.deviceId,
            )
            val pubEv = unscoped.items.singleOrNull { it.id == pubCommitted.event.id }
            assertNotNull(pubEv)
            assertEquals("evt-pub-anchor", pubEv.replyTo?.eventId)
            assertNull(pubEv.mailConsentReceipt)
            assertNull(pubEv.historyDeviceId)
            assertEquals(commitAt + 72L * 3_600_000L, pubEv.proactive?.expiresAtMs)
            assertEquals("帮你补上", pubEv.proactive?.sourceLabel)
            assertTrue(unscoped.items.none { it.id == mailCommitted.event.id })
            assertTrue(unscoped.items.none { it.id == "proactive:sig-mail-unflagged" })

            // Scoped page for owner device DOES see their MAIL_WATCH event
            val scopedOwner = dialogue.page(
                after = 0,
                limit = 100,
                conversationId = convMail,
                legacyClient = false,
                supportsReplyRef = true,
                viewerDeviceId = owner.deviceId,
            )
            val mailEv = scopedOwner.items.singleOrNull { it.id == mailCommitted.event.id }
            assertNotNull(mailEv)
            assertNull(mailEv.proactive?.expiresAtMs)
            assertEquals("邮件跟进", mailEv.proactive?.sourceLabel)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `E1 recall_gap and E2 news_followup lifecycle delay prompt constraints and heartbeat gate`() = runBlocking {
        // 1. Heartbeat disabled: "...后边我就不记得了" -> 0 loops, 0 model calls
        run {
            val dir = Files.createTempDirectory("c2-hb-off").toFile()
            val now = AtomicLong(epochMsAt(2026, 12, 5, 10, 0))
            val modelCalls = AtomicInteger(0)
            val model = BoundedStubModelClient { _, _ ->
                modelCalls.incrementAndGet()
                UIMessage.assistant("""{"commitments":[],"openLoop":{"question_summary":"北宋年号","answer_summary":"未补全","intent":"recall_gap","completeness":3,"stakes":1,"search_query":"北宋年号"}}""")
            }
            val engine = ProactiveEngine(
                l1Filter = L1DeterministicFilter(persistenceFile = File(dir, "proactive/l1-filter.json")),
                l2Judge = CloudProactiveL2Judge(model),
                restraintGate = ProactiveRestraintGate(
                    quietHours = QuietHoursConfig(zoneId = shanghai),
                    budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
                    persistenceFile = File(dir, "proactive/restraint-gate.json"),
                    heartbeatSeed = HeartbeatConfig(intervalMinutes = 0),
                ),
            )
            val kernel = CloudAgentKernel(
                dataDir = dir,
                modelClient = model,
                masterSecretOverride = "c2-off-secret",
                publicL2ModelClient = model,
                proactiveEngine = engine,
                timezone = shanghai,
                clockMs = now::get,
            )
            try {
                val convId = "conv-c2-off"
                assertTrue(
                    kernel.orchestrationStore.dialogue.append(
                        DialogueEvent(
                            id = "evt-c2-off",
                            kind = DialogueEventKinds.USER_MESSAGE,
                            role = "user",
                            text = "北宋前面几个年号我知道，后边我就不记得了",
                            topicId = "t-off",
                            conversationId = convId,
                        )
                    )
                )
                val scorerOff = app.amber.cloud.proactive.OpenLoopScorer(
                    store = kernel.orchestrationStore.openLoops,
                    restraintGate = kernel.proactiveEngine.restraintGate,
                    wakeupStore = kernel.proactiveWakeupStore,
                    memoryModeProvider = { app.amber.core.model.ConversationMemoryMode.ENABLED },
                    clockMs = now::get,
                )
                val anchorOff = app.amber.cloud.proactive.OpenLoopTurnAnchor(
                    ownerId = "owner",
                    conversationId = convId,
                    originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    eventId = "evt-c2-off",
                    sourceHeadSeq = kernel.orchestrationStore.dialogue.findEvent("evt-c2-off")!!.seq,
                    quotedEventId = null,
                )
                val prepared = scorerOff.prepare(
                    anchor = anchorOff,
                    userText = "北宋前面几个年号我知道，后边我就不记得了",
                    assistantText = "我也一时没背全",
                )
                assertNull(prepared)
                assertFalse(
                    kernel.commitmentExtractor.enqueue(
                        conversationId = convId,
                        userText = "北宋前面几个年号我知道，后边我就不记得了",
                        assistantText = "我也一时没背全",
                        openLoopAnchor = anchorOff,
                    )
                )
                kernel.commitmentExtractor.awaitIdle()
                assertEquals(0, modelCalls.get())
                assertTrue(kernel.orchestrationStore.openLoops.listLoops().isEmpty())
            } finally {
                closeKernel(kernel)
                dir.deleteRecursively()
            }
        }

        // 2-6. Heartbeat enabled: E1 recall_gap + E2 news_followup + no search_query + judge system prompts
        val dir = Files.createTempDirectory("c2-e1-e2").toFile()
        val now = AtomicLong(epochMsAt(2026, 12, 5, 9, 0))
        val capturedSystemPrompts = CopyOnWriteArrayList<String>()
        var judgeDelta = false
        val l2Model = BoundedStubModelClient { messages, _ ->
            capturedSystemPrompts.add(messages.first().toText())
            val body = if (!judgeDelta) {
                """{"has_substantial_delta":false,"title":"暂无新进展","summary":"暂无新进展","delivery_text":"","score":8,"resolves_loop":false}"""
            } else {
                """{"has_substantial_delta":true,"title":"欧盟AI法案有后续","summary":"欧盟理事会正式批准法案","delivery_text":"欧盟理事会今日正式批准AI法案（路透社，2026-12-06），补齐你昨天关注的最终表决结果。","score":22,"resolves_loop":true}"""
            }
            UIMessage.assistant(body).copy(usage = TokenUsage(promptTokens = 140, completionTokens = 60, totalTokens = 200))
        }
        val engine = ProactiveEngine(
            l1Filter = L1DeterministicFilter(persistenceFile = File(dir, "proactive/l1-filter.json")),
            l2Judge = CloudProactiveL2Judge(l2Model),
            restraintGate = ProactiveRestraintGate(
                quietHours = QuietHoursConfig(enabled = false, zoneId = shanghai),
                budgetConfig = InterruptionBudgetConfig(zoneId = shanghai),
                persistenceFile = File(dir, "proactive/restraint-gate.json"),
                heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
            ),
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = l2Model,
            masterSecretOverride = "c2-e1-e2-secret",
            publicL2ModelClient = l2Model,
            proactiveEngine = engine,
            timezone = shanghai,
            clockMs = now::get,
        )
        try {
            val convId = "conv-c2-main"
            val dialogue = kernel.orchestrationStore.dialogue
            val openLoops = kernel.orchestrationStore.openLoops
            val scorer = app.amber.cloud.proactive.OpenLoopScorer(
                store = openLoops,
                restraintGate = kernel.proactiveEngine.restraintGate,
                wakeupStore = kernel.proactiveWakeupStore,
                memoryModeProvider = { app.amber.core.model.ConversationMemoryMode.ENABLED },
                clockMs = now::get,
            )
            kernel.conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))

            // 2. E1 recall_gap: user says "...后边我就不记得了", model returns recall_gap c=3 s=1 with search_query -> ACTIVE with s=2
            assertTrue(
                dialogue.append(
                    DialogueEvent(
                        id = "evt-recall-1",
                        kind = DialogueEventKinds.USER_MESSAGE,
                        role = "user",
                        text = "北宋前面几个年号我知道，后边我就不记得了",
                        topicId = "t-r1",
                        conversationId = convId,
                    )
                )
            )
            val recallPrepared = scorer.prepare(
                anchor = app.amber.cloud.proactive.OpenLoopTurnAnchor(
                    ownerId = "owner",
                    conversationId = convId,
                    originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    eventId = "evt-recall-1",
                    sourceHeadSeq = dialogue.findEvent("evt-recall-1")!!.seq,
                    quotedEventId = null,
                ),
                userText = "北宋前面几个年号我知道，后边我就不记得了",
                assistantText = "我也一时没背全",
            )
            assertNotNull(recallPrepared, "RECALL_GAP cue must pass OpenLoopScorer.prepare")
            val recallScore = app.amber.cloud.proactive.OpenLoopScoreDto(
                intent = OpenLoopStore.INTENT_RECALL_GAP,
                completeness = 3,
                stakes = 1,
                searchQuery = "北宋年号完整列表",
            )
            scorer.apply(
                prepared = recallPrepared,
                parsed = recallScore.copy(searchQuery = null, targetUrl = "https://example.org/song"),
                userText = "北宋前面几个年号我知道，后边我就不记得了",
                assistantText = "我也一时没背全",
                commitmentConversationId = convId,
            )
            assertTrue(openLoops.listLoops(conversationId = convId).isEmpty())
            scorer.apply(
                prepared = recallPrepared,
                parsed = recallScore,
                userText = "北宋前面几个年号我知道，后边我就不记得了",
                assistantText = "我也一时没背全",
                commitmentConversationId = convId,
            )
            val recallLoop = openLoops.listLoops(conversationId = convId).single()
            assertEquals(OpenLoopRecord.STATUS_ACTIVE, recallLoop.status)
            assertEquals(2, recallLoop.stakes)
            assertEquals(OpenLoopStore.INTENT_RECALL_GAP, recallLoop.details.intent)
            assertEquals(recallScore.searchQuery, recallLoop.details.questionSummary)
            assertEquals("", recallLoop.details.answerSummary)

            // Verify E1 judge prompt includes recall_gap & general constraints
            var fetchCount = 0
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                fetchCount++
                PublicEvidenceFetchResult(
                    sourceLabel = "公开搜索",
                    sourceUrl = "https://example.org/song",
                    factId = "song-$fetchCount",
                    factVersion = "v$fetchCount",
                    normalizedText = "北宋年号：建隆、乾德、开宝、太平兴国……",
                    rawSnippet = "北宋年号：建隆、乾德、开宝、太平兴国……",
                )
            }
            judgeDelta = false
            assertIs<HeartbeatTickOutcome.NoDeltaSilent>(kernel.runHeartbeatDigTick(now.get()))
            val recallPrompt = capturedSystemPrompts.last()
            assertTrue(recallPrompt.contains("不超过 18 字"))
            assertTrue(recallPrompt.contains("第一句就是新事实本身"))
            assertTrue(recallPrompt.contains("补上了"))
            assertTrue(recallPrompt.contains("昨天没接上的"))
            openLoops.closeLoop(recallLoop.id, OpenLoopRecord.STATUS_RESOLVED, now.get())

            // 5. E2 news_followup WITHOUT search_query -> 0 loops created
            assertTrue(
                dialogue.append(
                    DialogueEvent(
                        id = "evt-news-noq",
                        kind = DialogueEventKinds.USER_MESSAGE,
                        role = "user",
                        text = "欧盟AI法案今天表决了吗？",
                        topicId = "t-n0",
                        conversationId = convId,
                    )
                )
            )
            val noQueryPrepared = scorer.prepare(
                anchor = app.amber.cloud.proactive.OpenLoopTurnAnchor(
                    ownerId = "owner",
                    conversationId = convId,
                    originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    eventId = "evt-news-noq",
                    sourceHeadSeq = dialogue.findEvent("evt-news-noq")!!.seq,
                    quotedEventId = null,
                ),
                userText = "欧盟AI法案今天表决了吗？",
                assistantText = "目前委员会已通过草案",
            )!!
            // A complete answer still prevents a recall dig, independently of wording.
            scorer.apply(
                prepared = noQueryPrepared,
                parsed = recallScore.copy(completeness = 7, searchQuery = "欧盟AI法案表决"),
                userText = "欧盟AI法案今天表决了吗？",
                assistantText = "目前委员会已通过草案",
                commitmentConversationId = convId,
            )
            assertTrue(openLoops.listLoops(statuses = OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES, conversationId = convId).isEmpty())
            scorer.apply(
                prepared = noQueryPrepared,
                parsed = app.amber.cloud.proactive.OpenLoopScoreDto(
                    questionSummary = "欧盟AI法案表决",
                    answerSummary = "委员会已通过草案",
                    intent = OpenLoopStore.INTENT_NEWS_FOLLOWUP,
                    completeness = 8,
                    stakes = 2,
                    searchQuery = null,
                ),
                userText = "欧盟AI法案今天表决了吗？",
                assistantText = "目前委员会已通过草案",
                commitmentConversationId = convId,
            )
            assertTrue(openLoops.listLoops(statuses = OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES, conversationId = convId).isEmpty())

            // 3. E2 news_followup Turn 1 with c=8 & search_query -> OBSERVING, tick does NOT search
            val newsCreatedAt = now.get()
            val newsScore = app.amber.cloud.proactive.OpenLoopScoreDto(
                questionSummary = "欧盟AI法案最终表决",
                answerSummary = "委员会已通过草案",
                intent = OpenLoopStore.INTENT_NEWS_FOLLOWUP,
                completeness = 8,
                stakes = 2,
                searchQuery = "EU AI Act final vote result",
            )
            scorer.apply(
                prepared = noQueryPrepared,
                parsed = newsScore,
                userText = "欧盟AI法案今天表决了吗？",
                assistantText = "目前委员会已通过草案",
                commitmentConversationId = convId,
            )
            val newsObserving = openLoops.listLoops(statuses = OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES, conversationId = convId).single()
            assertEquals(OpenLoopRecord.STATUS_OBSERVING, newsObserving.status)
            assertEquals(0, newsObserving.maxAttempts)
            assertEquals(newsCreatedAt + OpenLoopStore.OBSERVING_LIFETIME_MS, newsObserving.expiresAtMs)
            scorer.apply(
                prepared = noQueryPrepared.copy(candidates = listOf(newsObserving)),
                parsed = newsScore.copy(reactivateLoopId = newsObserving.id),
                userText = "欧盟AI法案今天表决了吗？",
                assistantText = "目前委员会已通过草案",
                commitmentConversationId = convId,
            )
            assertEquals(newsObserving, openLoops.getLoop(newsObserving.id))

            val fetchesBeforeObservingTick = fetchCount
            now.addAndGet(35 * 60_000L)
            assertIs<HeartbeatTickOutcome.Skipped>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals(fetchesBeforeObservingTick, fetchCount, "OBSERVING news loop must not trigger search")

            // 4. E2 Turn 2 reactivation: <12h does NOT dig; >=12h digs; no-delta -> silent; delta -> published with "新闻后续" and +72h expiry
            assertTrue(
                dialogue.append(
                    DialogueEvent(
                        id = "evt-news-reask",
                        kind = DialogueEventKinds.USER_MESSAGE,
                        role = "user",
                        text = "欧盟AI法案表决有新消息吗？",
                        topicId = "t-n1",
                        conversationId = convId,
                    )
                )
            )
            val reactivateAt = now.get()
            val newsReaskPrepared = scorer.prepare(
                anchor = app.amber.cloud.proactive.OpenLoopTurnAnchor(
                    ownerId = "owner",
                    conversationId = convId,
                    originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                    eventId = "evt-news-reask",
                    sourceHeadSeq = dialogue.findEvent("evt-news-reask")!!.seq,
                    quotedEventId = null,
                ),
                userText = "欧盟AI法案表决有新消息吗？",
                assistantText = "暂时还是草案阶段",
            )!!
            scorer.apply(
                prepared = newsReaskPrepared,
                parsed = app.amber.cloud.proactive.OpenLoopScoreDto(
                    questionSummary = "欧盟AI法案最终表决",
                    answerSummary = "暂时还是草案阶段",
                    intent = OpenLoopStore.INTENT_NEWS_FOLLOWUP,
                    completeness = 8,
                    stakes = 2,
                    searchQuery = "EU AI Act final vote result",
                    reactivateLoopId = newsObserving.id,
                ),
                userText = "欧盟AI法案表决有新消息吗？",
                assistantText = "暂时还是草案阶段",
                commitmentConversationId = convId,
            )
            val newsActive = openLoops.getLoop(newsObserving.id)!!
            assertEquals(OpenLoopRecord.STATUS_ACTIVE, newsActive.status)
            assertEquals(reactivateAt + OpenLoopStore.NEWS_FIRST_CHECK_DELAY_MS, newsActive.nextCheckAtMs)
            assertEquals(2, newsActive.maxAttempts)
            assertEquals(minOf(newsCreatedAt + OpenLoopStore.MAX_LATENT_LIFETIME_MS, reactivateAt + OpenLoopStore.OBSERVING_LIFETIME_MS), newsActive.expiresAtMs)

            // 11h after reactivation (<12h) -> must NOT dig
            now.set(reactivateAt + 11L * 3_600_000L)
            assertIs<HeartbeatTickOutcome.Skipped>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals(fetchesBeforeObservingTick, fetchCount, "News loop must wait 12h before first dig")

            // 12h after reactivation -> attempt 1: no substantial delta -> silent + verify E2 judge prompt
            now.set(reactivateAt + 12L * 3_600_000L)
            judgeDelta = false
            assertIs<HeartbeatTickOutcome.NoDeltaSilent>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals(fetchesBeforeObservingTick + 1, fetchCount)
            val afterFirst = assertNotNull(openLoops.getLoop(newsActive.id))
            assertEquals(now.get() + OpenLoopStore.LOW_COMPLETENESS_RETRY_GAP_MS, afterFirst.nextCheckAtMs)
            assertNull(openLoops.selectNextDueLoop(now.get() + 60_000))
            val newsPrompt = capturedSystemPrompts.last()
            assertTrue(newsPrompt.contains("有后续"))
            assertTrue(newsPrompt.contains("新事实一句 + 出处"))
            assertTrue(newsPrompt.contains("has_substantial_delta=false"))

            // A tier-3 result still publishes to the global page when notifications are disabled.
            now.addAndGet(OpenLoopStore.LOW_COMPLETENESS_RETRY_GAP_MS)
            val publishAt = now.get()
            kernel.proactiveEngine.restraintGate.updateConfig(dailyMaxNotifications = 0, nowEpochMs = publishAt)
            judgeDelta = true
            val published = assertIs<HeartbeatTickOutcome.Published>(kernel.runHeartbeatDigTick(publishAt))
            val stored = dialogue.findEvent(published.eventId)!!
            assertEquals("新闻后续", stored.proactive?.sourceLabel)
            assertEquals(publishAt + 72L * 3_600_000L, stored.proactive?.expiresAtMs)
            assertEquals(true, stored.proactive?.silent)
            assertTrue(dialogue.page(0, 100).items.any { it.id == published.eventId })
            assertEquals(0, kernel.proactiveEngine.restraintGate.statusSnapshot(publishAt).notificationsToday)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }
}
