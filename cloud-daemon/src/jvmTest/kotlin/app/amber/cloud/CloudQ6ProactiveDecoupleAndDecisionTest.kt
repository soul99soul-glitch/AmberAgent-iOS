package app.amber.cloud

import app.amber.ai.core.TokenUsage
import app.amber.ai.core.Tool
import app.amber.ai.ui.UIMessage
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.config.CloudConfigLoader
import app.amber.cloud.config.ConfigurationEnvelopePayload
import app.amber.cloud.config.ConfigurationImportKey
import app.amber.cloud.config.ConfigurationImportRequest
import app.amber.cloud.config.ConfigurationPatch
import app.amber.cloud.config.CredentialMutation
import app.amber.cloud.config.CredentialPatch
import app.amber.cloud.config.GeminiDecisionsSettingsPatch
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.PushMessagePayload
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.proactive.HeartbeatConfig
import app.amber.cloud.proactive.HeartbeatTickOutcome
import app.amber.cloud.proactive.InterruptionBudgetConfig
import app.amber.cloud.proactive.L2EvaluationRequest
import app.amber.cloud.proactive.OpenLoopTurnAnchor
import app.amber.cloud.proactive.ProactiveDecisionPreFilter
import app.amber.cloud.proactive.ProactiveEngine
import app.amber.cloud.proactive.ProactiveRestraintGate
import app.amber.cloud.proactive.PublicDeltaPreFilterDecision
import app.amber.cloud.proactive.PublicEvidenceFetchResult
import app.amber.cloud.proactive.QuietHoursConfig
import app.amber.cloud.proactive.SignalPreFilterDecision
import app.amber.cloud.proactive.TurnPreFilterDecision
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import com.nimbusds.jose.EncryptionMethod
import com.nimbusds.jose.JOSEObjectType
import com.nimbusds.jose.JWEAlgorithm
import com.nimbusds.jose.JWEHeader
import com.nimbusds.jose.JWEObject
import com.nimbusds.jose.Payload
import com.nimbusds.jose.crypto.RSAEncrypter
import com.nimbusds.jose.jwk.RSAKey
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.file.Files
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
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

class CloudQ6ProactiveDecoupleAndDecisionTest {
    private val shanghai = ZoneId.of("Asia/Shanghai")
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    @Test
    fun heartbeatInsightNeverSendsBeforeAppendOrOnReplay() = runBlocking {
        val dir = Files.createTempDirectory("insight-append").toFile()
        val now = epochMsAt(2026, 12, 12, 13, 0)
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> UIMessage.assistant("{}") },
            masterSecretOverride = "append-test", clockMs = { now })
        try {
            pairIosWithPush(kernel)
            val pushes = CopyOnWriteArrayList<PushMessagePayload>()
            kernel.gatewayState.pushSender = PushSender { pushes.add(it); Result.success(Unit) }
            val signal = app.amber.cloud.proactive.ProactiveTriggerSignal.ProactiveInsightSignal(
                "ins_proof", "proof", 0, "评审", "提前确认时间", "cross_source", timestampEpochMs = now)
            val result = kernel.proactiveEngine.processSignal(signal, "", null, now)
                as app.amber.cloud.proactive.ProactiveRunResult.PushedAtL3
            assertEquals(true, kernel.deliverProactiveCardToOwner(result).durablyRecorded)
            kernel.deliverProactiveCardToOwner(result)
            assertEquals(1, pushes.size)
            kernel.orchestrationStore.close()
            val failed = kernel.deliverProactiveCardToOwner(result.copy(l1Delta = result.l1Delta.copy(signalId = "ins_failed")))
            assertEquals(false, failed.durablyRecorded)
            assertEquals(1, pushes.size)
        } finally { closeKernel(kernel); dir.deleteRecursively() }
    }

    @Test
    fun heartbeatSeedDefaultsOnlyWhenMissing() {
        val dir = Files.createTempDirectory("heartbeat-seed").toFile()
        try {
            val vault = app.amber.cloud.security.EnvelopeCredentialVault(File(dir, "vault"), masterSecretOverride = "seed-test")
            val config = File(dir, "amberd.json")
            fun interval(env: Map<String, String> = emptyMap()) =
                CloudConfigLoader.loadAndIngest(config, env, vault).toHeartbeatConfig().intervalMinutes
            assertEquals(30, interval())
            config.writeText("""{"proactive":{"heartbeat_interval_minutes":0}}""")
            assertEquals(0, interval())
            for ((value, expected) in mapOf("37" to 37, "0" to 0, "invalid" to 0, "1" to 0)) {
                assertEquals(expected, interval(mapOf(CloudConfigLoader.ENV_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES to value)))
            }
        } finally { dir.deleteRecursively() }
    }

    private fun epochMsAt(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        LocalDateTime.of(year, month, day, hour, minute)
            .atZone(shanghai)
            .toInstant()
            .toEpochMilli()

    private class StubBoundedModel(
        private val replyFn: suspend (List<UIMessage>) -> UIMessage,
    ) : CloudModelClient {
        val callCount = AtomicInteger(0)
        override val supportsBoundedOutput: Boolean = true
        override suspend fun generateReply(messages: List<UIMessage>, tools: List<Tool>): UIMessage {
            callCount.incrementAndGet()
            return replyFn(messages)
        }
        override suspend fun generateReplyBounded(messages: List<UIMessage>, tools: List<Tool>, maxOutputTokens: Int): UIMessage {
            callCount.incrementAndGet()
            return replyFn(messages)
        }
    }

    private fun closeKernel(kernel: CloudAgentKernel) = runBlocking {
        kernel.stopProactiveLoop()
        kernel.commitmentExtractor.closeAndJoin()
        kernel.conversationTagger.closeAndJoin()
        kernel.supertagStore.close()
        kernel.agentRegistry.close()
        kernel.orchestrationStore.close()
    }

    private fun pairIosWithPush(kernel: CloudAgentKernel): CloudGatewayState.PairResult.Success {
        val paired = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "Owner iPhone")
            as CloudGatewayState.PairResult.Success
        val device = kernel.gatewayState.findDeviceById(paired.deviceId)!!
        assertEquals(200, kernel.gatewayState.registerPushToken(device, "apns-q6-token", "production").first)
        return paired
    }

    private suspend fun seedPublicLoop(
        kernel: CloudAgentKernel,
        nowMs: Long,
        eventId: String,
        question: String,
        topicKey: String = "",
    ): OpenLoopRecord {
        if (kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID) == null) {
            kernel.conversationStorage.saveConversation(
                Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList())
            )
        }
        val anchor = DialogueEvent(
            id = eventId,
            kind = DialogueEventKinds.USER_MESSAGE,
            role = "user",
            text = question,
            topicId = "topic-$eventId",
            conversationId = PRIMARY_CONVERSATION_ID.toString(),
        )
        assertTrue(kernel.orchestrationStore.dialogue.append(anchor))
        val loop = assertNotNull(
            kernel.orchestrationStore.openLoops.createOrUpdateLatentLoop(
                ownerId = "owner",
                conversationId = PRIMARY_CONVERSATION_ID.toString(),
                originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                anchorEventId = anchor.id,
                anchorPreview = question,
                questionSummary = question,
                answerSummary = "此前尚无定论",
                intent = "public_followup",
                completeness = 2,
                stakes = 3,
                searchQuery = question,
                sourceHeadSeq = assertNotNull(kernel.orchestrationStore.dialogue.findEvent(anchor.id)).seq,
                nowMs = nowMs,
            )
        )
        if (topicKey.isNotBlank()) {
            // Update topicKey via same loop if needed; default openloop:{id} is unique per loop
        }
        return loop
    }

    @Test
    fun `heartbeat quiet hours and cooldown record silent notes with zero APNs push while daytime high value pushes normally`() = runBlocking {
        val dir = Files.createTempDirectory("cloud-q6-heartbeat-decouple").toFile()
        val now = AtomicLong(epochMsAt(2026, 12, 16, 23, 30))
        val capturedPushes = CopyOnWriteArrayList<PushMessagePayload>()
        val judgeModel = StubBoundedModel {
            UIMessage.assistant(
                """{"has_substantial_delta":true,"title":"欧盟法案最新表决","summary":"理事会正式批准最终文本","delivery_text":"欧盟理事会已正式批准最终文本（路透社，2026-12-16）。","score":22,"resolves_loop":true}"""
            ).copy(usage = TokenUsage(promptTokens = 100, completionTokens = 40, totalTokens = 140))
        }
        val gate = ProactiveRestraintGate(
            quietHours = QuietHoursConfig(enabled = true, zoneId = shanghai),
            budgetConfig = InterruptionBudgetConfig(dailyMaxPushes = 5, topicCooldownMs = 2 * 3_600_000L, zoneId = shanghai),
            persistenceFile = File(dir, "restraint-gate.json"),
            heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
        )
        val engine = ProactiveEngine(
            l2Judge = { error("not used directly") },
            restraintGate = gate,
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = judgeModel,
            masterSecretOverride = "q6-heartbeat",
            proactiveEngine = engine,
            clockMs = now::get,
            publicL2ModelClient = judgeModel,
        )
        try {
            val ios = pairIosWithPush(kernel)
            kernel.gatewayState.pushSender = PushSender { payload ->
                capturedPushes.add(payload)
                Result.success(Unit)
            }

            // 1. 免打扰时段（23:30）：后台静默发现仍可运行并写入动态便签，但不发 APNs、不扣强推送额度
            val nightLoop = seedPublicLoop(kernel, now.get(), "evt-night-q", "欧盟法案表决结果出来了吗")
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                PublicEvidenceFetchResult("公开搜索", "https://example.org/eu-vote", "eu-vote", "v1", "EU council approved final text", "EU council approved final text")
            }
            val nightOutcome = assertIs<HeartbeatTickOutcome.Saved>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals("silent_note", nightOutcome.mode)
            assertEquals(nightLoop.id, nightOutcome.loopId)
            val saved = assertNotNull(kernel.orchestrationStore.openLoops.getLoop(nightLoop.id))
            assertEquals(OpenLoopRecord.STATUS_ACTIVE, saved.status)
            assertTrue(saved.details.deliveredFactKeys.isEmpty())
            val signal = gate.listSilentDiscoveries().single().signalId
            val dialogue = kernel.orchestrationStore.dialogue
            assertNull(dialogue.findEvent("proactive:$signal"))
            assertTrue(dialogue.projectionEventsAfter(0).none { it.kind == DialogueEventKinds.PROACTIVE_MESSAGE })
            val next = app.amber.cloud.orchestration.DialogueInput(
                "after-note", "owner", "after", "message", "最近怎么样", "after",
            )
            assertTrue(dialogue.append(DialogueEvent(next.id, DialogueEventKinds.USER_MESSAGE, "user", next.text, next.topicId)))
            assertTrue(dialogue.recentReplyTargets(next).none { it.eventId == "proactive:$signal" })
            assertTrue(kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)!!.messageNodes.isEmpty())
            assertTrue(capturedPushes.isEmpty(), "免打扰时段严禁触发 APNs 强推送")
            assertEquals(0, gate.statusSnapshot(now.get()).pushesToday, "静默落盘不得扣减强推日额")
            assertEquals(0, gate.statusSnapshot(now.get()).heartbeatDeliveriesToday)
            assertEquals(1, gate.listSilentDiscoveries().size)
            assertEquals("silent_note", kernel.proactiveRunHistoryStore.recent().first().outcome)

            // GET /v2/proactive/summary 暴露 silentNotes 供前端/诊断读取
            testApplication {
                application { configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel)) }
                val summaryResp = client.get("/v2/proactive/summary") { bearerAuth(ios.token) }
                assertEquals(200, summaryResp.status.value)
                val summaryObj = json.parseToJsonElement(summaryResp.bodyAsText()).jsonObject
                val silentNotes = summaryObj["silentNotes"]!!.jsonArray
                assertEquals(1, silentNotes.size)
                assertEquals("quiet_hours", silentNotes.single().jsonObject["suppressionReason"]!!.jsonPrimitive.content)
            }

            // 2. 次日白天（10:00）高分发现：按规则正常触发 APNs 强推送并扣减额度
            val dayTime = epochMsAt(2026, 12, 17, 10, 0)
            now.set(dayTime)
            val dayLoop = seedPublicLoop(kernel, dayTime, "evt-day-q", "美联储今天公布利率了吗")
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                PublicEvidenceFetchResult("公开搜索", "https://example.org/fed", "fed-rate", "v1", "Fed announced rate decision", "Fed announced rate decision")
            }
            val dayOutcome = assertIs<HeartbeatTickOutcome.Published>(kernel.runHeartbeatDigTick(dayTime))
            assertEquals(dayLoop.id, dayOutcome.loopId)
            assertEquals(1, capturedPushes.size, "白天高价值发现应正常触发 APNs 强推送")
            assertFalse(capturedPushes.single().silent)
            assertEquals(1, gate.statusSnapshot(dayTime).pushesToday)
            assertEquals(1, gate.statusSnapshot(dayTime).heartbeatDeliveriesToday)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `geminiDecisions pre-filter drives heartbeat public delta and commitment-openloop turn gating with clean fallback`() = runBlocking {
        val dir = Files.createTempDirectory("cloud-q6-decision-integration").toFile()
        val now = AtomicLong(epochMsAt(2026, 12, 16, 10, 0))
        val dueIso = Instant.ofEpochMilli(now.get() + 2 * 3_600_000L)
            .atZone(shanghai)
            .format(DateTimeFormatter.ISO_OFFSET_DATE_TIME)

        val model = StubBoundedModel { messages ->
            val prompt = messages.first().toText()
            if (prompt.contains("公开事实差异核验器")) {
                UIMessage.assistant(
                    """{"has_substantial_delta":true,"title":"核验通过","summary":"有实质进展","delivery_text":"已有明确新进展（官方公告，2026-12-16）。","score":18,"resolves_loop":true}"""
                ).copy(usage = TokenUsage(80, 30, 110))
            } else {
                UIMessage.assistant(
                    """{"commitments":[{"text":"法务复核合同","due_at":"$dueIso","confidence":0.92,"explicit_reminder":false}]}"""
                ).copy(usage = TokenUsage(80, 30, 110))
            }
        }

        var nextPublicDeltaDecision: (() -> PublicDeltaPreFilterDecision?) = {
            PublicDeltaPreFilterDecision(hasSubstantialDelta = false, deltaProbability = 0.08)
        }
        var nextTurnDecision: (() -> TurnPreFilterDecision?) = {
            TurnPreFilterDecision(
                hasCommitment = true,
                hasOpenLoop = false,
                userResolved = false,
                commitmentProbability = 0.91,
                openLoopProbability = 0.12,
                resolvedProbability = 0.02,
            )
        }
        val fakePreFilter = object : ProactiveDecisionPreFilter {
            override suspend fun preFilterSignal(request: L2EvaluationRequest): SignalPreFilterDecision? = null
            override suspend fun preFilterPublicDelta(
                questionSummary: String,
                answerSummary: String,
                evidenceSnippet: String,
                intent: String,
            ): PublicDeltaPreFilterDecision? = nextPublicDeltaDecision()
            override suspend fun preFilterTurn(userText: String, assistantText: String): TurnPreFilterDecision? =
                nextTurnDecision()
        }

        val gate = ProactiveRestraintGate(
            quietHours = QuietHoursConfig(enabled = false, zoneId = shanghai),
            persistenceFile = File(dir, "restraint-gate.json"),
            heartbeatSeed = HeartbeatConfig(intervalMinutes = 30),
        )
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = model,
            masterSecretOverride = "q6-decision-int",
            proactiveEngine = ProactiveEngine(l2Judge = { error("unused") }, restraintGate = gate),
            clockMs = now::get,
            publicL2ModelClient = model,
            decisionPreFilter = fakePreFilter,
        )
        try {
            // 1. Heartbeat 公开证据预筛：Decision 1 返回 hasSubstantialDelta=false -> 0 次生成式 judge 调用
            val loop1 = seedPublicLoop(kernel, now.get(), "evt-pf-1", "新标准什么时候生效")
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                PublicEvidenceFetchResult("公开搜索", "https://example.org/std", "std-1", "v1", "Same old boilerplate", "Same old boilerplate")
            }
            val noDelta = assertIs<HeartbeatTickOutcome.NoDeltaSilent>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals("decision_prefilter_no_delta", noDelta.reason)
            assertEquals(0, model.callCount.get(), "Decision 1 预筛判无增量时不得调用生成式模型")

            // 2. Decision 1 抛出异常（模拟超时/故障）-> 干净回退到生成式 judgePublicDelta，零回归
            now.addAndGet(35 * 60_000L)
            val loop2 = seedPublicLoop(kernel, now.get(), "evt-pf-2", "芯片发布会改期了吗")
            nextPublicDeltaDecision = { throw java.net.SocketTimeoutException("simulated timeout") }
            kernel.heartbeatDigOrchestrator.publicFetcherOverride = {
                PublicEvidenceFetchResult("公开搜索", "https://example.org/chip", "chip-1", "v2", "Official announcement: moved to Friday", "Official announcement: moved to Friday")
            }
            val fallbackPublished = assertIs<HeartbeatTickOutcome.Published>(kernel.runHeartbeatDigTick(now.get()))
            assertEquals(loop2.id, fallbackPublished.loopId)
            assertEquals(1, model.callCount.get(), "预筛异常后必须回退生成式 judge 完成发布")

            // 3. CommitmentExtractor 预筛：一句无法命中旧正则（无时间锚点与提醒关键词）的自然表达，
            //    经 Decision 1 判定 hasCommitment=true 后成功抽取承诺
            val nonRegexText = "合同先放我桌上，法务复核一下"
            assertFalse(app.amber.cloud.proactive.CommitmentExtractor.passesRegexGate(nonRegexText))
            assertTrue(
                kernel.commitmentExtractor.enqueue(
                    conversationId = PRIMARY_CONVERSATION_ID.toString(),
                    userText = nonRegexText,
                    assistantText = "好的，我记一下",
                )
            )
            kernel.commitmentExtractor.awaitIdle()
            assertEquals(2, model.callCount.get())
            assertTrue(kernel.proactiveWakeupStore.listPending().any { it.title == "法务复核合同" })

            // 4. Decision 1 判定纯闲聊（hasCommitment=false, hasOpenLoop=false）-> 0 次主模型调用
            val callsBeforeNoise = model.callCount.get()
            nextTurnDecision = {
                TurnPreFilterDecision(
                    hasCommitment = false,
                    hasOpenLoop = false,
                    userResolved = false,
                    commitmentProbability = 0.05,
                    openLoopProbability = 0.08,
                    resolvedProbability = 0.01,
                )
            }
            val latestSeq = kernel.orchestrationStore.dialogue.latestOwnerUserEvent(PRIMARY_CONVERSATION_ID.toString())!!.seq
            val anchor = OpenLoopTurnAnchor("owner", PRIMARY_CONVERSATION_ID.toString(), DEFAULT_CLOUD_ORIGIN_LEDGER_ID, "evt-pf-1", latestSeq, null)
            kernel.commitmentExtractor.enqueue(
                conversationId = PRIMARY_CONVERSATION_ID.toString(),
                userText = "今天天气真不错",
                assistantText = "是呀，阳光很好",
                openLoopAnchor = anchor,
            )
            kernel.commitmentExtractor.awaitIdle()
            assertEquals(callsBeforeNoise, model.callCount.get(), "预筛判为闲聊时不得调用主模型")

            // 5. Decision 1 判定 userResolved=true -> 自动关闭活跃 loop 且 0 次主模型调用
            nextTurnDecision = {
                TurnPreFilterDecision(
                    hasCommitment = false,
                    hasOpenLoop = false,
                    userResolved = true,
                    commitmentProbability = 0.02,
                    openLoopProbability = 0.01,
                    resolvedProbability = 0.96,
                )
            }
            kernel.commitmentExtractor.enqueue(
                conversationId = PRIMARY_CONVERSATION_ID.toString(),
                userText = "我刚自己确认过了，没事啦",
                assistantText = "好的",
                openLoopAnchor = anchor,
            )
            kernel.commitmentExtractor.awaitIdle()
            assertEquals(callsBeforeNoise, model.callCount.get())
            assertEquals(OpenLoopRecord.STATUS_RESOLVED, kernel.orchestrationStore.openLoops.getLoop(loop1.id)?.status)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }

    @Test
    fun `geminiDecisions configuration loads from env and hot-reloads via JWE without leaking API key`() = testApplication {
        val dir = Files.createTempDirectory("cloud-q6-gemini-config").toFile()
        val env = mapOf(
            "AMBER_MASTER_KEY" to "q6-config-master",
            CloudConfigLoader.ENV_GEMINI_DECISIONS_ENABLED to "true",
            CloudConfigLoader.ENV_GEMINI_DECISIONS_API_KEY to "fake-gemini-env-secret-99999",
        )
        val daemon = loadConfiguredDaemon(dir, env = env)
        val kernel = daemon.kernel
        val manager = assertNotNull(kernel.configurationManager)
        val pair = kernel.gatewayState.pairDevice(kernel.gatewayState.issuePairingTicket(), "ios", "Owner iPhone")
            as CloudGatewayState.PairResult.Success
        application { configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel)) }
        try {
            // 1. 从 env 自动激活 geminiDecisionPreFilter 且不泄露密钥
            assertNotNull(manager.snapshot().geminiDecisionPreFilter)
            val initialResp = client.get("/v2/configuration") { bearerAuth(pair.token) }.bodyAsText()
            assertFalse(initialResp.contains("fake-gemini-env-secret"))
            val initialObj = json.parseToJsonElement(initialResp).jsonObject
            val gdInitial = initialObj["geminiDecisions"]!!.jsonObject
            assertTrue(gdInitial["enabled"]!!.jsonPrimitive.boolean)
            assertTrue(gdInitial["effectiveActive"]!!.jsonPrimitive.boolean)
            assertTrue(gdInitial["apiKeyConfigured"]!!.jsonPrimitive.boolean)
            assertEquals("gemini-decision-1", gdInitial["modelId"]!!.jsonPrimitive.content)

            // 2. 通过 JWE /v2/configuration 热关闭 geminiDecisions -> snapshot 即时回退为 null
            val importKey = json.decodeFromString<ConfigurationImportKey>(
                client.get("/v2/configuration/import-key") { bearerAuth(pair.token) }.bodyAsText()
            )
            val disablePayload = ConfigurationEnvelopePayload(
                version = 1,
                gatewayId = importKey.gatewayId,
                deviceId = importKey.deviceId,
                requestId = "disable-gd-1",
                expectedRevision = 0,
                issuedAt = importKey.serverTime,
                expiresAt = importKey.serverTime + 300,
                configuration = ConfigurationPatch(
                    geminiDecisions = GeminiDecisionsSettingsPatch(enabled = false),
                ),
                credentials = CredentialPatch(
                    geminiDecisionsApiKey = CredentialMutation("delete"),
                ),
            )
            val publicRsa = RSAKey.parse(importKey.publicJwk.toString()).toRSAPublicKey()
            val sealed = JWEObject(
                JWEHeader.Builder(JWEAlgorithm.RSA_OAEP_256, EncryptionMethod.A256GCM)
                    .keyID(importKey.kid)
                    .type(JOSEObjectType("amber-config+jwe"))
                    .build(),
                Payload(json.encodeToString(disablePayload)),
            ).apply { encrypt(RSAEncrypter(publicRsa)) }.serialize()

            val updateResp = client.post("/v2/configuration") {
                bearerAuth(pair.token)
                setBody(json.encodeToString(ConfigurationImportRequest(sealed)))
            }
            assertEquals(200, updateResp.status.value, updateResp.bodyAsText())
            assertNull(manager.snapshot().geminiDecisionPreFilter)
            assertNull(kernel.decisionPreFilter)
        } finally {
            closeKernel(kernel)
            dir.deleteRecursively()
        }
    }
}
