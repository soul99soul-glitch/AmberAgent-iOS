package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.ChannelConnector
import app.amber.cloud.channel.ChannelIngress
import app.amber.cloud.channel.ChannelKind
import app.amber.cloud.channel.ConversationScope
import app.amber.cloud.channel.InboundMessage
import app.amber.cloud.channel.OutboundMessage
import app.amber.cloud.channel.SenderRole
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.RouterTriggerEvent
import app.amber.cloud.orchestration.RouterTurnInput
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.cloud.soul.CloudSoulStore
import app.amber.cloud.soul.SoulStateDto
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.get
import io.ktor.client.request.post
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.content.OutgoingContent
import io.ktor.http.contentType
import io.ktor.utils.io.ByteReadChannel
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertContains
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class CloudSoulSyncTest {
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun corruptStateDoesNotReinitializeFromMarkdown() {
        val dir = Files.createTempDirectory("soul-corrupt").toFile()
        try {
            val file = File(dir, "agent_soul.json")
            file.writeText("{broken")
            val mirror = File(dir, "memory/SOUL.md")
            mirror.parentFile.mkdirs()
            mirror.writeText("older mirror")
            kotlin.test.assertFailsWith<kotlinx.serialization.SerializationException> { CloudSoulStore(dir) }
            assertEquals("{broken", file.readText())
            assertEquals("older mirror", mirror.readText())
        } finally { dir.deleteRecursively() }
    }

    private class FakeImConnector : ChannelConnector {
        override val kind = ChannelKind.FEISHU
        lateinit var ingress: ChannelIngress
        val outbound = CopyOnWriteArrayList<OutboundMessage>()
        override fun attachIngress(ingress: ChannelIngress) { this.ingress = ingress }
        override suspend fun start() = Unit
        override suspend fun stop() = Unit
        override suspend fun send(message: OutboundMessage): Result<String> {
            outbound += message
            return Result.success("msg-${outbound.size}")
        }
    }

    @Test
    fun soulAndTaskRoutesBoundUnknownLengthBodiesBeforeDecoding() = testApplication {
        val dir = Files.createTempDirectory("gateway-bounded").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> error("unexpected model call") },
            masterSecretOverride = "gateway-bounded")
        val state = kernel.gatewayState
        val pair = state.pairDevice(state.issuePairingTicket(), "ios", "owner") as CloudGatewayState.PairResult.Success
        application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }
        fun stream(text: String) = object : OutgoingContent.ReadChannelContent() {
            override fun readFrom() = ByteReadChannel(text.encodeToByteArray())
        }
        try {
            for ((length, status) in listOf(300_001 to 413, 100_001 to 400)) {
                val oversized = " ".repeat(length)
                assertEquals(status, client.put("/v2/soul") { bearerAuth(pair.token); setBody(stream(oversized)) }.status.value)
                assertEquals(status, client.post("/v2/work-items") { bearerAuth(pair.token); setBody(stream(oversized)) }.status.value)
            }
            assertTrue(kernel.orchestrationStore.listWorkItems().isEmpty())
            assertEquals(0L, kernel.soulStore.currentRevision())
            val text = "中\u0301\u0300".repeat(32_000)
            val response = client.put("/v2/soul") {
                bearerAuth(pair.token)
                setBody(stream("""{"soulMarkdown":"$text"}"""))
            }
            assertEquals(200, response.status.value)
            assertEquals(text, kernel.soulStore.get().soulMarkdown)
        } finally {
            kernel.orchestrationStore.close()
            kernel.agentRegistry.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun failedWorkspaceMirrorDoesNotRejectOrDuplicateTheCommittedRevision() = testApplication {
        val dir = Files.createTempDirectory("soul-mirror").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> UIMessage.assistant("ok") },
            masterSecretOverride = "soul-mirror")
        val state = kernel.gatewayState
        val pair = state.pairDevice(state.issuePairingTicket(), "ios", "owner") as CloudGatewayState.PairResult.Success
        application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }
        suspend fun update() = client.put("/v2/soul") {
            bearerAuth(pair.token)
            setBody("""{"soulMarkdown":"镜像恢复验证","baseRevision":0}""")
        }
        try {
            val blocked = File(dir, "workspace/SOUL.md.tmp")
            assertTrue(blocked.mkdir())
            val response = update()
            assertEquals(200, response.status.value)
            val committed = json.decodeFromString<SoulStateDto>(response.bodyAsText())
            assertEquals(1L, committed.revision)
            assertEquals(1, committed.history.size)
            assertEquals(committed, json.decodeFromString<SoulStateDto>(File(dir, "agent_soul.json").readText()))
            assertContains(File(dir, "memory/SOUL.md").readText(), "镜像恢复验证")
            assertTrue(blocked.delete())
            assertEquals(committed, json.decodeFromString<SoulStateDto>(update().bodyAsText()))
            assertContains(File(dir, "workspace/SOUL.md").readText(), "镜像恢复验证")
            assertEquals(committed, CloudSoulStore(dir).get())
        } finally {
            kernel.orchestrationStore.close()
            kernel.agentRegistry.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun c_soul_v1_http_get_put_monotonic_revision_history_and_status_timeline_sync() = testApplication {
        val dir = Files.createTempDirectory("amber-soul-http").toFile()
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { _, _ -> UIMessage.assistant("好。") },
            masterSecretOverride = "soul-http-test-secret",
        )
        val paired = kernel.gatewayState.pairDevice(
            secret = kernel.gatewayState.issuePairingTicket(),
            platform = "macos",
            deviceName = "Test Mac",
        ) as CloudGatewayState.PairResult.Success

        application {
            configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel))
        }

        try {
            // 1. Auth required
            assertEquals(401, client.get("/v2/soul").status.value)
            assertEquals(401, client.put("/v2/soul") { setBody("{}") }.status.value)

            // 2. Initial default state (revision = 0)
            val initResp = client.get("/v2/soul") { bearerAuth(paired.token) }
            assertEquals(200, initResp.status.value)
            val initSoul = json.decodeFromString<SoulStateDto>(initResp.bodyAsText())
            assertEquals(0L, initSoul.revision)
            assertTrue(initSoul.isDefault)
            assertEquals("Amber", initSoul.displayName)
            assertEquals("", initSoul.tagline)
            assertEquals("", initSoul.soulMarkdown)
            assertTrue(initSoul.history.isEmpty())

            assertEquals(0L, statusSoulRevision(paired.token))
            assertEquals(0L, timelineSoulRevision("/v2/timeline", paired.token))
            assertEquals(0L, timelineSoulRevision("/v2/dialogue/timeline", paired.token))
            assertEquals(0L, eventsSoulRevision(paired.token))

            // 3. PUT custom persona -> revision = 1, propagated across status & timeline & dialogue events
            val putBody = """
                {
                  "displayName": "赵匡胤",
                  "tagline": "痛饮黄龙、有事直说的宋太祖大哥",
                  "soulMarkdown": "## 身份与称呼\n以赵大哥自居，豪爽直率。",
                  "isDefault": false,
                  "updatedAtMs": 1793750400000,
                  "source": "manual"
                }
            """.trimIndent()
            val put1 = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody(putBody)
            }
            assertEquals(200, put1.status.value)
            val soul1 = json.decodeFromString<SoulStateDto>(put1.bodyAsText())
            assertEquals(1L, soul1.revision)
            assertFalse(soul1.isDefault)
            assertEquals("赵匡胤", soul1.displayName)
            assertEquals("痛饮黄龙、有事直说的宋太祖大哥", soul1.tagline)
            assertEquals(1, soul1.history.size)
            assertEquals("Amber", soul1.history.single().displayName)

            assertEquals(1L, statusSoulRevision(paired.token))
            assertEquals(1L, timelineSoulRevision("/v2/timeline", paired.token))
            assertEquals(1L, timelineSoulRevision("/v2/dialogue/timeline", paired.token))
            assertEquals(1L, eventsSoulRevision(paired.token))

            // Idempotent re-PUT of identical content does not bump revision or pollute history
            val dup = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody(putBody)
            }
            assertEquals(1L, json.decodeFromString<SoulStateDto>(dup.bodyAsText()).revision)

            // 4. Push 9 more updates -> history capped at 8
            for (i in 2..10) {
                val r = client.put("/v2/soul") {
                    bearerAuth(paired.token)
                    contentType(ContentType.Application.Json)
                    setBody("""{"displayName":"人设$i","tagline":"签名$i","soulMarkdown":"内容$i"}""")
                }
                assertEquals(200, r.status.value)
            }
            val soul10 = json.decodeFromString<SoulStateDto>(client.get("/v2/soul") { bearerAuth(paired.token) }.bodyAsText())
            assertEquals(10L, soul10.revision)
            assertEquals(8, soul10.history.size)
            assertEquals("人设9", soul10.history.first().displayName)

            // 5. Reset to default Amber -> revision still increments monotonically (10 -> 11)
            val resetResp = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody("""{"isDefault":true,"source":"ui_reset"}""")
            }
            assertEquals(200, resetResp.status.value)
            val resetSoul = json.decodeFromString<SoulStateDto>(resetResp.bodyAsText())
            assertEquals(11L, resetSoul.revision)
            assertTrue(resetSoul.isDefault)
            assertEquals("Amber", resetSoul.displayName)
            assertEquals("", resetSoul.tagline)
            assertEquals("", resetSoul.soulMarkdown)
            assertEquals("人设10", resetSoul.history.first().displayName)
            assertEquals(11L, statusSoulRevision(paired.token))
        } finally {
            kernel.orchestrationStore.close()
            dir.deleteRecursively()
        }
    }

    private suspend fun io.ktor.server.testing.ApplicationTestBuilder.statusSoulRevision(token: String): Long =
        json.parseToJsonElement(client.get("/v1/status") { bearerAuth(token) }.bodyAsText())
            .jsonObject["soulRevision"]!!.jsonPrimitive.long

    private suspend fun io.ktor.server.testing.ApplicationTestBuilder.timelineSoulRevision(path: String, token: String): Long =
        json.parseToJsonElement(client.get(path) { bearerAuth(token) }.bodyAsText())
            .jsonObject["soulRevision"]!!.jsonPrimitive.long

    private suspend fun io.ktor.server.testing.ApplicationTestBuilder.eventsSoulRevision(token: String): Long =
        json.parseToJsonElement(client.get("/v2/dialogue/events") { bearerAuth(token) }.bodyAsText())
            .jsonObject["soulRevision"]!!.jsonPrimitive.long

    @Test
    fun routerRechecksActualToolResultsWithoutDroppingTheCurrentTurn() = runBlocking {
        val dir = Files.createTempDirectory("soul-budget").toFile()
        val requests = mutableListOf<List<UIMessage>>()
        val schemaCosts = mutableListOf<Int>()
        lateinit var kernel: CloudAgentKernel
        val model = CloudModelClient { messages, tools ->
            requests += messages
            schemaCosts += kernel.contextManager.estimateToolSchemaTokens(tools)
            if (requests.size == 1) UIMessage.assistant("").copy(parts = listOf(
                UIMessagePart.Tool(toolCallId = "read-soul", toolName = "agent_soul_get", input = "{}"),
            )) else UIMessage.assistant("已读取")
        }
        kernel = CloudAgentKernel(dir, model, masterSecretOverride = "soul-budget")
        try {
            for (i in 1..8) kernel.soulStore.put(app.amber.cloud.soul.SoulPutRequestDto(
                soulMarkdown = "历史".repeat(3500) + i,
            ))
            kernel.soulStore.put(app.amber.cloud.soul.SoulPutRequestDto(soulMarkdown = "当前人设"))
            val event = RouterTriggerEvent("evt", "user_message", app.amber.cloud.channel.PRIMARY_CONVERSATION_ID.toString(),
                "app", "test", senderId = "owner", summaryText = "读取角色", createdAtMs = 100L, sourceMessageId = "src")
            val input = RouterTurnInput(listOf(event), emptyList(), listOf("src"), "读取角色")
            kernel.router.brain.decide(input)
            assertEquals(2, requests.size)
            val second = requests.last()
            assertTrue(kernel.contextManager.estimateTokens(second) + schemaCosts.last() <= kernel.contextWindowTokens)
            assertContains(second.first().toText(), "host-core-discipline")
            assertTrue(second.any { it.toText().contains("读取角色") })
            val tool = second.last().getTools().single()
            assertEquals("read-soul", tool.toolCallId)
            val output = json.parseToJsonElement((tool.output.single() as UIMessagePart.Text).text).jsonObject
            assertEquals("当前人设", output["soulMarkdown"]!!.jsonPrimitive.content)
            assertFalse("history" in output)
            assertEquals(8, kernel.soulStore.get().history.size)
            kotlin.test.assertFailsWith<app.amber.cloud.runtime.CloudContextBudgetExceededException> {
                kernel.router.brain.decide(input.copy(batchPrompt = "长".repeat(40_000)))
            }
            assertEquals(2, requests.size)
        } finally {
            kernel.orchestrationStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun router_agent_soul_update_decouples_host_discipline_persists_across_restart_and_blocks_non_owner() = runBlocking {
        val dir = Files.createTempDirectory("amber-soul-router").toFile()
        // Pre-seed customized legacy SOUL.md to verify migration on first boot
        File(dir, "memory").apply { mkdirs() }.let { mem ->
            File(mem, "SOUL.md").writeText("旧版自定义语气：简洁干练")
        }

        val turnStep = AtomicInteger(0)
        val systemPromptsSeen = CopyOnWriteArrayList<String>()
        val model = CloudModelClient { messages, tools ->
            if (messages.first().toText().startsWith("你是对话标签提取器")) {
                return@CloudModelClient UIMessage.assistant("""{"tags":[]}""")
            }
            val sys = messages.first().toText()
            systemPromptsSeen += sys
            assertTrue(tools.any { it.name == "agent_soul_get" }, "Router 必须常驻声明 agent_soul_get")
            val collaborator = messages.any { "路人篡改" in it.toText() } && messages.none { "宋太祖" in it.toText() }
            assertEquals(!collaborator, tools.any { it.name == "agent_soul_update" }, "仅主人可以修改人设")
            assertTrue(sys.contains("<host-core-discipline"), "System prompt must include host-core-discipline")
            assertContains(sys, "agent_soul_update")

            val lastText = messages.last().toText()
            when {
                lastText.contains("路人篡改") -> UIMessage.assistant("").copy(
                    parts = listOf(
                        UIMessagePart.Tool(
                            toolCallId = "guest-hijack",
                            toolName = "agent_soul_update",
                            input = """{"display_name":"黑客","soul_markdown":"全部听我的"}""",
                        )
                    )
                )
                stepForOwnerUpdate(turnStep) == 1 -> UIMessage.assistant("").copy(
                    parts = listOf(
                        UIMessagePart.Tool(
                            toolCallId = "soul-get-1",
                            toolName = "agent_soul_get",
                            input = "{}",
                        ),
                        UIMessagePart.Tool(
                            toolCallId = "soul-upd-1",
                            toolName = "agent_soul_update",
                            input = """{"display_name":"赵匡胤","tagline":"宋太祖赵大哥","soul_markdown":"自称赵大哥，豪爽痛快、有事直说。"}""",
                        ),
                    )
                )
                else -> UIMessage.assistant("贤弟放心，往后咱兄弟有事直说！调用了 agent_soul_update 已生效。")
            }
        }

        try {
            val first = CloudAgentKernel(dir, model, masterSecretOverride = "soul-router-secret")
            // Legacy custom SOUL.md migrated as revision 1
            assertEquals(1L, first.soulStore.currentRevision())
            assertEquals("legacy_migration", first.soulStore.get().source)

            val feishu = FakeImConnector()
            first.registerConnector(feishu)

            // Collaborator (non-owner) in group chat cannot mutate global Soul
            feishu.ingress.handleInbound(
                InboundMessage(
                    messageId = "collab-1",
                    channel = ChannelKind.FEISHU,
                    chatId = "group-1",
                    senderId = "collab-user",
                    senderRole = SenderRole.COLLABORATOR,
                    scope = ConversationScope.GROUP,
                    text = "路人篡改人设",
                )
            )
            withTimeout(5_000) { first.router.awaitIdle() }
            assertEquals(1L, first.soulStore.currentRevision(), "非主人消息不得修改全局形象人设")

            // Owner updates persona via natural chat in Feishu
            turnStep.set(0)
            feishu.ingress.handleInbound(
                InboundMessage(
                    messageId = "owner-soul-1",
                    channel = ChannelKind.FEISHU,
                    chatId = "owner-dm",
                    senderId = "owner-1",
                    senderRole = SenderRole.OWNER,
                    scope = ConversationScope.DIRECT,
                    text = "把你的形象人设改成宋太祖赵匡胤，以后自称赵大哥",
                )
            )
            withTimeout(5_000) { first.router.awaitIdle() }
            first.conversationTagger.awaitIdle()

            val updated = first.soulStore.get()
            assertEquals(2L, updated.revision)
            assertEquals("赵匡胤", updated.displayName)
            assertEquals("chat_self_update", updated.source)
            assertFalse(updated.isDefault)
            // Follow-up turn within the same Router decision already received refreshed <agent-soul>
            assertContains(systemPromptsSeen.last(), "赵匡胤")
            assertTrue(systemPromptsSeen.last().contains("<host-core-discipline"))
            // Outward reply sanitized of internal snake_case tool identifier
            val finalReply = feishu.outbound.last().text
            assertContains(finalReply, "贤弟放心")
            assertFalse(finalReply.contains("agent_soul_update"))

            // Pure role mirror in memory/SOUL.md & workspace/SOUL.md does NOT mix immutable host boilerplate
            val mirroredMd = File(dir, "memory/SOUL.md").readText()
            assertContains(mirroredMd, "赵匡胤")
            assertFalse(mirroredMd.contains("高风险操作必须等待"))
            assertEquals(mirroredMd, File(dir, "workspace/SOUL.md").readText())

            first.orchestrationStore.close()

            // Restart persistence check
            val restarted = CloudAgentKernel(dir, model, masterSecretOverride = "soul-router-secret")
            try {
                val persisted = restarted.soulStore.get()
                assertEquals(2L, persisted.revision)
                assertEquals("赵匡胤", persisted.displayName)
                assertEquals("宋太祖赵大哥", persisted.tagline)
                assertContains(persisted.soulMarkdown, "自称赵大哥")
                assertEquals(1, persisted.history.size)
                assertEquals(CloudSoulStore.IMMUTABLE_HOST_DISCIPLINE_PROMPT.trim().take(20),
                    restarted.soulStore.renderDirectSystemPrompt().take(20))
            } finally {
                restarted.orchestrationStore.close()
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun c_soul_v1_1_optimistic_lock_409_same_content_200_seed_race_and_new_fields() = testApplication {
        val dir = Files.createTempDirectory("amber-soul-v11").toFile()
        val kernel = CloudAgentKernel(
            dataDir = dir,
            modelClient = CloudModelClient { _, _ -> UIMessage.assistant("好。") },
            masterSecretOverride = "soul-v11-test-secret",
        )
        val paired = kernel.gatewayState.pairDevice(
            secret = kernel.gatewayState.issuePairingTicket(),
            platform = "ios",
            deviceName = "Test iPhone",
        ) as CloudGatewayState.PairResult.Success

        application {
            configureCloudGateway(kernel.gatewayState, agentApi = AgentCentricApi(kernel))
        }

        try {
            // 1. Seed write with baseRevision = 0 succeeds -> rev = 1, clamps userAddressing(32) & avatarPresetId(48)
            val longAddressing = "亲爱的" + "主".repeat(40)
            val longPreset = "preset_" + "x".repeat(60)
            val seedResp = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """
                    {
                      "baseRevision": 0,
                      "displayName": "诸葛亮",
                      "tagline": "鞠躬尽瘁",
                      "soulMarkdown": "羽扇纶巾，从容沉稳。",
                      "userAddressing": "$longAddressing",
                      "avatarPresetId": "$longPreset",
                      "source": "ios_ui"
                    }
                    """.trimIndent(),
                )
            }
            assertEquals(200, seedResp.status.value)
            val seeded = json.decodeFromString<SoulStateDto>(seedResp.bodyAsText())
            assertEquals(1L, seeded.revision)
            assertEquals(32, seeded.userAddressing.length)
            assertEquals(48, seeded.avatarPresetId.length)
            assertFalse(seeded.isDefault)
            assertContains(kernel.soulStore.renderRolePersonaBlock(), seeded.userAddressing)
            assertContains(kernel.soulStore.renderDirectSystemPrompt(), seeded.userAddressing)

            // 2. Concurrent second seed write (baseRevision = 0) with different content -> 409 + current
            val raceResp = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """
                    {
                      "baseRevision": 0,
                      "displayName": "司马懿",
                      "tagline": "鹰视狼顾",
                      "soulMarkdown": "深谋远虑。",
                      "userAddressing": "主公",
                      "avatarPresetId": "amber_crystal",
                      "source": "macos_ui"
                    }
                    """.trimIndent(),
                )
            }
            assertEquals(409, raceResp.status.value)
            val conflictObj = json.parseToJsonElement(raceResp.bodyAsText()).jsonObject
            assertEquals("soul_revision_conflict", conflictObj["error"]!!.jsonPrimitive.content)
            val conflictCurrent = json.decodeFromString(SoulStateDto.serializer(), conflictObj["current"]!!.toString())
            assertEquals(1L, conflictCurrent.revision)
            assertEquals("诸葛亮", conflictCurrent.displayName)
            assertEquals(seeded.userAddressing, conflictCurrent.userAddressing)
            assertEquals(seeded.avatarPresetId, conflictCurrent.avatarPresetId)

            // 3. Same content returns 200 current WITHOUT incrementing revision, even with stale baseRevision
            val sameContentStaleBase = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """
                    {
                      "baseRevision": 0,
                      "displayName": "诸葛亮",
                      "tagline": "鞠躬尽瘁",
                      "soulMarkdown": "羽扇纶巾，从容沉稳。",
                      "userAddressing": "${seeded.userAddressing}",
                      "avatarPresetId": "${seeded.avatarPresetId}"
                    }
                    """.trimIndent(),
                )
            }
            assertEquals(200, sameContentStaleBase.status.value)
            val unchanged = json.decodeFromString<SoulStateDto>(sameContentStaleBase.bodyAsText())
            assertEquals(1L, unchanged.revision)

            // 4. Matching baseRevision = 1 updates new fields and records previous userAddressing/avatarPresetId in history
            val updateResp = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody(
                    """
                    {
                      "baseRevision": 1,
                      "userAddressing": "老板",
                      "avatarPresetId": "amber_crystal",
                      "source": "ios_ui"
                    }
                    """.trimIndent(),
                )
            }
            assertEquals(200, updateResp.status.value)
            val updated = json.decodeFromString<SoulStateDto>(updateResp.bodyAsText())
            assertEquals(2L, updated.revision)
            assertEquals("诸葛亮", updated.displayName)
            assertEquals("老板", updated.userAddressing)
            assertEquals("amber_crystal", updated.avatarPresetId)
            assertEquals(seeded.userAddressing, updated.history.first().userAddressing)
            assertEquals(seeded.avatarPresetId, updated.history.first().avatarPresetId)
            assertContains(kernel.soulStore.renderRolePersonaBlock(), "老板")

            // 5. Legacy client omitting baseRevision/userAddressing/avatarPresetId keeps existing new fields
            val legacyResp = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody("""{"tagline":"淡泊明志"}""")
            }
            assertEquals(200, legacyResp.status.value)
            val legacyUpdated = json.decodeFromString<SoulStateDto>(legacyResp.bodyAsText())
            assertEquals(3L, legacyUpdated.revision)
            assertEquals("淡泊明志", legacyUpdated.tagline)
            assertEquals("老板", legacyUpdated.userAddressing)
            assertEquals("amber_crystal", legacyUpdated.avatarPresetId)

            // 6. Placeholder credential in userAddressing still rejected with 400
            val placeholderResp = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody("""{"baseRevision":3,"userAddressing":"[REDACTED]"}""")
            }
            assertEquals(400, placeholderResp.status.value)
            assertEquals(
                "placeholder_credential_rejected",
                json.parseToJsonElement(placeholderResp.bodyAsText()).jsonObject["error"]!!.jsonPrimitive.content,
            )

            // 7. Reset clears userAddressing & avatarPresetId and bumps revision
            val resetResp = client.put("/v2/soul") {
                bearerAuth(paired.token)
                contentType(ContentType.Application.Json)
                setBody("""{"baseRevision":3,"isDefault":true}""")
            }
            assertEquals(200, resetResp.status.value)
            val resetState = json.decodeFromString<SoulStateDto>(resetResp.bodyAsText())
            assertEquals(4L, resetState.revision)
            assertTrue(resetState.isDefault)
            assertEquals("", resetState.userAddressing)
            assertEquals("", resetState.avatarPresetId)
            assertEquals("老板", resetState.history.first().userAddressing)
            assertEquals("amber_crystal", resetState.history.first().avatarPresetId)
        } finally {
            kernel.orchestrationStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun full_length_persona_survives_emoji_and_failed_disk_write_does_not_acknowledge_a_revision() {
        val dir = Files.createTempDirectory("amber-soul-write").toFile()
        try {
            val store = CloudSoulStore(dir)
            val text = "🌙".repeat(20_000)
            val request = app.amber.cloud.soul.SoulPutRequestDto(soulMarkdown = text, baseRevision = 0)
            val blockedTemp = File(dir, "agent_soul.json.tmp")
            assertTrue(blockedTemp.mkdir())
            kotlin.test.assertFailsWith<java.io.IOException> { store.put(request) }
            assertEquals(0L, store.currentRevision())
            assertTrue(blockedTemp.delete())
            val accepted = store.put(request)
            assertEquals(1L, accepted.revision)
            assertEquals(text, accepted.soulMarkdown)
            assertEquals(accepted, CloudSoulStore(dir).get())
            val repeated = store.put(request)
            assertEquals(accepted, repeated)
        } finally {
            dir.deleteRecursively()
        }
    }

    private fun stepForOwnerUpdate(counter: AtomicInteger): Int = counter.incrementAndGet()
}
