package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.channel.OutboundCard
import app.amber.cloud.gateway.ApnsConfig
import app.amber.cloud.gateway.ApnsPushSender
import app.amber.cloud.gateway.ApprovalResolveRequest
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CompositePushSender
import app.amber.cloud.gateway.CrossDeviceInboxResponse
import app.amber.cloud.gateway.DeviceEventBus
import app.amber.cloud.gateway.DeviceEventTypes
import app.amber.cloud.gateway.DeviceEventsResponse
import app.amber.cloud.gateway.DeviceSessionCheckpoint
import app.amber.cloud.gateway.DeviceSessionCheckpointPutRequest
import app.amber.cloud.gateway.DeviceSessionCheckpointsResponse
import app.amber.cloud.gateway.FcmConfig
import app.amber.cloud.gateway.FcmPushSender
import app.amber.cloud.gateway.HandoffArtifactRef
import app.amber.cloud.gateway.HandoffContinuityPacket
import app.amber.cloud.gateway.HandoffCreateRequest
import app.amber.cloud.gateway.HandoffItem
import app.amber.cloud.gateway.HandoffListResponse
import app.amber.cloud.gateway.HandoffMessageAttachment
import app.amber.cloud.gateway.HandoffRecentMessage
import app.amber.cloud.gateway.HandoffToolSummary
import app.amber.cloud.gateway.HmsConfig
import app.amber.cloud.gateway.HmsPushSender
import app.amber.cloud.gateway.PendingApprovalDto
import app.amber.cloud.gateway.PushMessagePayload
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.RelayItemCreateRequest
import app.amber.cloud.gateway.RelayItemMetadata
import app.amber.cloud.gateway.SessionDto
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.proactive.L1Outcome
import app.amber.cloud.proactive.ProactiveRunResult
import app.amber.cloud.proactive.ProactiveUrgency
import app.amber.cloud.proactive.RestraintVerdict
import app.amber.cloud.proactive.TriggerCategory
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.delete
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.TextContent
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.file.Files
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class DeviceEventsAndContinuityTest {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    private fun tempDir(prefix: String): File = Files.createTempDirectory(prefix).toFile()

    private fun pairDevice(
        state: CloudGatewayState,
        platform: String,
        name: String,
    ): Pair<String, String> {
        val secret = state.issuePairingTicket()
        val result = state.pairDevice(secret = secret, platform = platform, deviceName = name)
        val success = result as CloudGatewayState.PairResult.Success
        return success.deviceId to success.token
    }

    @Test
    fun richReturnResultRoundTripsThroughPostInboxAndEvent() = testApplication {
        val state = CloudGatewayState(tempDir("handoff-rich"))
        val (_, sourceToken) = pairDevice(state, "macos", "Studio Mac")
        val (targetId, targetToken) = pairDevice(state, "ios", "iPhone")
        application { configureCloudGateway(state) }

        val relayResp = client.post("/v2/relay/items") {
            header(HttpHeaders.Authorization, "Bearer $sourceToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    RelayItemCreateRequest(
                        kind = "file",
                        mimeType = "text/plain",
                        text = "report body",
                        filename = "report.txt",
                        targetDeviceId = targetId,
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, relayResp.status)
        val uploadedRelay = json.decodeFromString<RelayItemMetadata>(relayResp.bodyAsText())

        val secret = "AQ.synthetic_example_credential_value"
        val messages = (1..13).map { HandoffRecentMessage("user", "消息 $it") } +
            HandoffRecentMessage(" ASSISTANT ", "已处理 $secret ${"🙂".repeat(4_000)}") +
            HandoffRecentMessage(
                "assistant",
                attachments = listOf(HandoffMessageAttachment(" ${uploadedRelay.id} ", " text/plain ", "报告 $secret (处理后).txt")),
            ) +
            HandoffRecentMessage("assistant", " ")
        val request = HandoffCreateRequest(
            conversationId = "legacy-conversation",
            sourceConversationId = "source-conversation",
            kind = " RETURN_RESULT ",
            summary = "处理完成",
            targetDeviceId = targetId,
            targetConversationId = " origin-conversation ",
            messages = messages,
            pendingTask = "检查 $secret",
        )
        val response = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $sourceToken")
            contentType(ContentType.Application.Json)
            setBody(Json(json) { encodeDefaults = false }.encodeToString(request))
        }
        assertEquals(HttpStatusCode.Created, response.status)
        val body = response.bodyAsText()
        val item = json.decodeFromString<HandoffItem>(body)
        assertEquals("return_result", item.kind)
        assertEquals("legacy-conversation", item.conversationId)
        assertEquals("source-conversation", item.sourceConversationId)
        assertEquals("origin-conversation", item.targetConversationId)
        assertEquals("Studio Mac", item.sourceDeviceName)
        assertFalse(body.contains(secret))
        assertTrue(item.pendingTask.orEmpty().contains("«已脱敏»"))
        val rich = item.messages
        assertEquals(15, rich.size)
        assertEquals(4_000, rich[13].text.codePointCount(0, rich[13].text.length))
        assertEquals("", rich.last().text)
        assertEquals(
            HandoffMessageAttachment(uploadedRelay.id, "text/plain", "报告 «已脱敏» (处理后).txt"),
            rich.last().attachments.single(),
        )
        assertEquals(12, item.recentMessages.size)
        assertEquals("消息 3", item.recentMessages.first().text)

        val inbox = client.get("/v2/handoff/latest") { header(HttpHeaders.Authorization, "Bearer $targetToken") }
        assertEquals(item, json.decodeFromString<HandoffListResponse>(inbox.bodyAsText()).items.single())
        val events = client.get("/v2/devices/self/events?wait=0") { header(HttpHeaders.Authorization, "Bearer $targetToken") }
        val handoffEvent = json.decodeFromString<DeviceEventsResponse>(events.bodyAsText())
            .events
            .single { it.type == DeviceEventTypes.HANDOFF_CREATED }
        assertEquals(json.parseToJsonElement(body).jsonObject, handoffEvent.payload)
    }

    @Test
    fun rejectsInvalidReturnTargetsAndRichMessageLimits() = testApplication {
        val state = CloudGatewayState(tempDir("handoff-validation"))
        val (_, token) = pairDevice(state, "macos", "Mac")
        val (targetId, _) = pairDevice(state, "ios", "iPhone")
        application { configureCloudGateway(state) }

        val relayResp = client.post("/v2/relay/items") {
            header(HttpHeaders.Authorization, "Bearer $token")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    RelayItemCreateRequest(
                        kind = "file",
                        mimeType = "text/plain",
                        text = "payload",
                        targetDeviceId = targetId,
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, relayResp.status)
        val uploadedRelay = json.decodeFromString<RelayItemMetadata>(relayResp.bodyAsText())

        val request = HandoffCreateRequest(
            kind = "return_result",
            summary = "结果",
            targetDeviceId = targetId,
            targetConversationId = "original",
        )
        val attachment = HandoffMessageAttachment(uploadedRelay.id, "text/plain", "文件")
        val message = HandoffRecentMessage("assistant", "完成", listOf(attachment))
        val cases = listOf(
            request.copy(kind = "unexpected") to "invalid_handoff_kind",
            request.copy(targetDeviceId = null) to "missing_return_result_target",
            request.copy(targetConversationId = " ") to "missing_return_result_target",
            request.copy(targetConversationId = "original\u0000second") to "invalid_target_conversation_id",
            request.copy(messages = listOf(message.copy(role = "system"))) to "invalid_message_role",
            request.copy(messages = listOf(message.copy(attachments = List(11) { attachment }))) to "too_many_attachments",
            request.copy(messages = listOf(message.copy(attachments = listOf(attachment.copy(relayId = ""))))) to "invalid_attachment_relay_id",
        )
        for ((invalid, error) in cases) {
            val response = client.post("/v2/handoff") {
                header(HttpHeaders.Authorization, "Bearer $token")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(invalid))
            }
            assertEquals(HttpStatusCode.BadRequest, response.status, error)
            assertEquals(error, json.parseToJsonElement(response.bodyAsText()).jsonObject["error"]?.jsonPrimitive?.content)
        }
    }

    @Test
    fun handoffBodyLimitIsExactly256KiBUtf8() = testApplication {
        val state = CloudGatewayState(tempDir("handoff-body-limit"))
        val (_, token) = pairDevice(state, "macos", "Mac")
        application { configureCloudGateway(state) }

        val prefix = """{"summary":"对话接力"}"""
        val atLimit = prefix + " ".repeat(262_144 - prefix.toByteArray(Charsets.UTF_8).size)
        for ((body, expected) in listOf(atLimit to HttpStatusCode.Created, "$atLimit " to HttpStatusCode.PayloadTooLarge)) {
            val response = client.post("/v2/handoff") {
                header(HttpHeaders.Authorization, "Bearer $token")
                contentType(ContentType.Application.Json)
                setBody(body)
            }
            assertEquals(expected, response.status)
        }
    }

    @Test
    fun resetsAnAheadCursorAndSignalsWhenReplayHasOverflowed() = testApplication {
        val state = CloudGatewayState(tempDir("plan-a-cursor"))
        val (sourceId, _) = pairDevice(state, "macos", "Mac")
        val (targetId, targetToken) = pairDevice(state, "ios", "iPhone")
        val source = state.findDeviceById(sourceId)!!
        val target = state.findDeviceById(targetId)!!
        val bus = DeviceEventBus(capacity = 2)
        bus.publish(DeviceEventTypes.HANDOFF_CREATED, source, targetDeviceId = source.id)
        assertTrue(bus.pollEvents(source, 0, 0).events.isEmpty())
        repeat(3) { bus.publish(DeviceEventTypes.HANDOFF_CREATED, source, targetDeviceId = targetId) }
        val overflow = bus.pollEvents(target, 1, 0)
        assertTrue(overflow.needsSnapshot)
        assertEquals(listOf(3L, 4L), overflow.events.map { it.seq })
        val reset = bus.pollEvents(target, 100, 0)
        assertTrue(reset.needsSnapshot)
        assertEquals(4L, reset.latestSeq)
        assertEquals(overflow.events, reset.events)
        val restartedBus = DeviceEventBus()
        repeat(2) { restartedBus.publish(DeviceEventTypes.HANDOFF_CREATED, source, targetDeviceId = targetId) }
        val afterRestart = restartedBus.pollEvents(target, 1, 0, sinceStreamId = reset.streamId)
        assertTrue(afterRestart.needsSnapshot)
        assertEquals(listOf(1L, 2L), afterRestart.events.map { it.seq })

        application { configureCloudGateway(state) }
        state.unpairDevice(targetId)
        val response = client.get("/v2/devices/self/events?wait=0") {
            header(HttpHeaders.Authorization, "Bearer $targetToken")
        }
        assertEquals(HttpStatusCode.Unauthorized, response.status)
    }

    @Test
    fun longPollEventsWakesImmediatelyAndFiltersByTargetAndSupportsSse() = testApplication {
        var nowSec = 1_766_000_000.0
        val pushedPayloads = CopyOnWriteArrayList<PushMessagePayload>()
        val state = CloudGatewayState(
            dataDir = tempDir("plan-a-events"),
            pushSender = PushSender { payload ->
                pushedPayloads += payload
                Result.success(Unit)
            },
            clockEpochSeconds = { nowSec },
        )
        val (macId, macToken) = pairDevice(state, "macos", "Studio Mac")
        val (iosId, iosToken) = pairDevice(state, "ios", "iPhone 18")
        val (_, androidToken) = pairDevice(state, "android", "Xiaomi")

        // Register APNs token for iPhone so handoff wakeup push fires asynchronously
        val iosDevice = state.findDeviceById(iosId)!!
        state.registerPushToken(iosDevice, "11223344556677889900aabbccddeeff", "production")

        application { configureCloudGateway(state) }

        // 1) iOS starts long-poll; Mac posts handoff with structured continuity -> iOS wakes in ms
        val (iosEvents, createdHandoff) = coroutineScope {
            val pollJob = async {
                client.get("/v2/devices/self/events?sinceSeq=0&wait=10") {
                    header(HttpHeaders.Authorization, "Bearer $iosToken")
                }
            }
            delay(60)
            val handoffResp = client.post("/v2/handoff") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        HandoffCreateRequest(
                            sourceConversationId = "conv-mac-1",
                            host = "mac",
                            title = "重构顶栏动效",
                            summary = "Mac 侧已经敲定 40pt 灵动位协议，请 iPhone 继续核对",
                            recentMessages = (1..10).map { idx ->
                                HandoffRecentMessage(
                                    role = if (idx % 2 == 1) "user" else "assistant",
                                    text = "第 $idx 轮讨论内容",
                                )
                            },
                            targetDeviceId = iosId,
                            continuity = HandoffContinuityPacket(
                                mode = "explicit_handoff",
                                topicTitle = "右上角 40pt 灵动位",
                                whatJustHappened = "刚完成协议核对，包含密钥 sk-1234567890abcdefghijklmnop 需自动脱敏",
                                toolSummaries = listOf(
                                    HandoffToolSummary(
                                        toolName = "xcodebuild",
                                        status = "completed",
                                        summary = "编译通过",
                                        timestampMs = 1_766_000_000_000L,
                                    ),
                                ),
                                artifactRefs = listOf(
                                    HandoffArtifactRef(
                                        id = "art-1",
                                        kind = "file",
                                        title = "ChatTopBarTrailingDock.swift",
                                        mimeType = "text/x-swift",
                                        relayId = "AQ.test_only_google_authorization_value",
                                        previewText = "40pt liquid glass button",
                                    ),
                                ),
                                workingMemories = listOf("用户偏好原生液态玻璃"),
                                openLoops = listOf("验证深色模式高光对比度"),
                                memoryRev = 12L,
                                soulRev = 4L,
                                activeTaskStatus = "running",
                                activeTaskLabel = "运行 iOS 单测",
                            ),
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, handoffResp.status)
            val created = json.decodeFromString<HandoffItem>(handoffResp.bodyAsText())
            val polled = withTimeout(3_000L) { pollJob.await() }
            assertEquals(HttpStatusCode.OK, polled.status)
            json.decodeFromString<DeviceEventsResponse>(polled.bodyAsText()) to created
        }

        // Verify continuity packet stored & redacted
        val continuity = assertNotNull(createdHandoff.continuity)
        assertEquals("conv-mac-1", createdHandoff.conversationId)
        assertEquals("explicit_handoff", continuity.mode)
        assertEquals(10, createdHandoff.recentMessages.size)
        assertFalse(continuity.whatJustHappened.contains("sk-1234567890abcdefghijklmnop"))
        assertEquals(1, continuity.toolSummaries.size)
        assertEquals(1, continuity.artifactRefs.size)
        assertFalse(continuity.artifactRefs.single().relayId.orEmpty().contains("AQ."))
        assertEquals(12L, continuity.memoryRev)
        assertEquals(4L, continuity.soulRev)
        assertEquals("running", continuity.activeTaskStatus)

        // iOS received the real-time handoff.created event
        assertEquals(1, iosEvents.events.size)
        val ev = iosEvents.events.single()
        assertEquals(DeviceEventTypes.HANDOFF_CREATED, ev.type)
        assertEquals(macId, ev.sourceDeviceId)
        assertEquals("macos", ev.sourcePlatform)
        assertEquals(iosId, ev.targetDeviceId)
        assertEquals(createdHandoff.id, ev.entityId)
        assertNotNull(ev.payload)

        // Mac (sender) and Android (non-target) do NOT receive the targeted handoff event
        val macPoll = json.decodeFromString<DeviceEventsResponse>(
            client.get("/v2/devices/self/events?sinceSeq=0&wait=0") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
            }.bodyAsText(),
        )
        assertTrue(macPoll.events.isEmpty())
        assertEquals(ev.seq, macPoll.latestSeq)

        val androidPoll = json.decodeFromString<DeviceEventsResponse>(
            client.get("/v2/devices/self/events?sinceSeq=0&wait=0") {
                header(HttpHeaders.Authorization, "Bearer $androidToken")
            }.bodyAsText(),
        )
        assertTrue(androidPoll.events.isEmpty())

        // Async lightweight wakeup push fired for iPhone without blocking POST /v2/handoff
        withTimeout(3_000L) {
            while (pushedPayloads.none { it.category == "amber.handoff.wakeup" }) {
                delay(20)
            }
        }
        val wakeupPush = pushedPayloads.first { it.category == "amber.handoff.wakeup" }
        assertEquals(iosId, wakeupPush.deviceId)
        assertEquals("amber.handoff.wakeup", wakeupPush.category)
        assertTrue(wakeupPush.silent)

        // 2) SSE format=sse drains matching events with id/event/data frames
        val sseResp = client.get("/v2/devices/self/events?sinceSeq=0&wait=0&format=sse") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
        }
        assertEquals(HttpStatusCode.OK, sseResp.status)
        val sseBody = sseResp.bodyAsText()
        assertTrue(sseBody.contains("id: ${ev.seq}\n"))
        assertTrue(sseBody.contains("event: handoff.created\n"))
        assertTrue(sseBody.contains("data: "))
    }

    @Test
    fun deviceEventReplayHonorsSseCursorAndDoesNotResurrectDeletedHandoffs() = testApplication {
        val state = CloudGatewayState(tempDir("handoff-replay"))
        val (_, sourceToken) = pairDevice(state, "macos", "Mac")
        val (target, targetToken) = pairDevice(state, "android", "Android")
        val (_, otherToken) = pairDevice(state, "android", "Other Android")
        application { configureCloudGateway(state) }

        val created = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $sourceToken")
            contentType(ContentType.Application.Json)
            setBody(json.encodeToString(HandoffCreateRequest(summary = "只交给目标设备", targetDeviceId = target)))
        }
        assertEquals(HttpStatusCode.Created, created.status)
        val handoff = json.decodeFromString<HandoffItem>(created.bodyAsText())
        suspend fun poll(token: String): DeviceEventsResponse = json.decodeFromString(
            client.get("/v2/devices/self/events?wait=0") {
                header(HttpHeaders.Authorization, "Bearer $token")
            }.bodyAsText(),
        )
        val event = poll(targetToken).events.single()
        assertEquals(handoff.id, event.entityId)
        assertTrue(poll(otherToken).events.isEmpty())

        val resumed = client.get("/v2/devices/self/events?wait=0&format=sse") {
            header(HttpHeaders.Authorization, "Bearer $targetToken")
            header("Last-Event-ID", event.seq.toString())
        }
        assertEquals("no", resumed.headers["X-Accel-Buffering"])
        assertFalse(resumed.bodyAsText().contains("event: handoff.created"))

        val reset = client.get("/v2/devices/self/events?wait=0&format=sse&sinceSeq=9999") {
            header(HttpHeaders.Authorization, "Bearer $targetToken")
        }.bodyAsText()
        assertTrue(reset.contains("event: stream.reset"))
        assertTrue(reset.contains("streamId"))

        val deleted = client.delete("/v2/handoff/${handoff.id}") {
            header(HttpHeaders.Authorization, "Bearer $targetToken")
        }
        assertEquals(HttpStatusCode.OK, deleted.status)
        assertTrue(poll(targetToken).events.isEmpty())
    }

    @Test
    fun passiveSessionCheckpointRoundTripTtlAndBroadcast() = testApplication {
        var nowSec = 1_766_100_000.0
        val state = CloudGatewayState(tempDir("plan-a-cp"), clockEpochSeconds = { nowSec })
        val (macId, macToken) = pairDevice(state, "macos", "MacBook Pro")
        val (_, iosToken) = pairDevice(state, "ios", "iPhone 18")

        application { configureCloudGateway(state) }

        val putResp = client.put("/v2/devices/self/checkpoint") {
            header(HttpHeaders.Authorization, "Bearer $macToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    DeviceSessionCheckpointPutRequest(
                        conversationId = "conv-mac-active",
                        title = "排查内存占用",
                        summary = "刚用 Instruments 抓了内存快照，发现缓存未释放",
                        recentMessages = (1..8).map { HandoffRecentMessage(role = "user", text = "消息 $it") },
                        continuity = HandoffContinuityPacket(
                            mode = "passive_checkpoint",
                            topicTitle = "排查内存占用",
                            whatJustHappened = "刚抓完快照准备修缓存上限",
                            openLoops = listOf("补充单元测试"),
                            activeTaskStatus = "idle",
                        ),
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.OK, putResp.status)
        val stored = json.decodeFromString<DeviceSessionCheckpoint>(putResp.bodyAsText())
        assertEquals(macId, stored.deviceId)
        assertEquals(6, stored.recentMessages.size)
        assertEquals("消息 3", stored.recentMessages.first().text)
        assertEquals(stored.updatedAtMs + 30 * 60_000L, stored.expiresAtMs)

        // iOS sees Mac's checkpoint AND receives handoff.checkpoint event
        val iosCheckpoints = json.decodeFromString<DeviceSessionCheckpointsResponse>(
            client.get("/v2/devices/checkpoints") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
            }.bodyAsText(),
        )
        assertEquals(1, iosCheckpoints.checkpoints.size)
        assertEquals(macId, iosCheckpoints.checkpoints.single().deviceId)

        val macCheckpoints = json.decodeFromString<DeviceSessionCheckpointsResponse>(
            client.get("/v2/devices/checkpoints") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
            }.bodyAsText(),
        )
        assertTrue(macCheckpoints.checkpoints.isEmpty())

        val iosEvents = json.decodeFromString<DeviceEventsResponse>(
            client.get("/v2/devices/self/events?sinceSeq=0&wait=0") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
            }.bodyAsText(),
        )
        assertTrue(iosEvents.events.any { it.type == DeviceEventTypes.HANDOFF_CHECKPOINT && it.entityId == macId })

        // After 31 minutes, checkpoint expires cleanly
        nowSec += 31 * 60.0
        val afterExpiry = json.decodeFromString<DeviceSessionCheckpointsResponse>(
            client.get("/v2/devices/checkpoints") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
            }.bodyAsText(),
        )
        assertTrue(afterExpiry.checkpoints.isEmpty())
    }

    @Test
    fun relayApprovalAndProactiveWhisperBroadcastOnDeviceEventBus() = testApplication {
        val dir = tempDir("plan-a-wiring")
        val kernel = CloudAgentKernel(
            dir,
            CloudModelClient { _, _ -> UIMessage.assistant("ok") },
            masterSecretOverride = "plan-a-test",
        )
        try {
            val state = kernel.gatewayState
            val (_, macToken) = pairDevice(state, "macos", "Mac")
            val (_, iosToken) = pairDevice(state, "ios", "iPhone")
            state.registerDecisionListener { sessionKey, _, _ ->
                state.getSession(sessionKey)?.let {
                    state.upsertSession(it.copy(state = "completed", pendingApproval = null))
                }
                true
            }

            application { configureCloudGateway(state) }

            // 1) Relay item -> relay.created
            val relayResp = client.post("/v2/relay/items") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        RelayItemCreateRequest(
                            kind = "clipboard",
                            mimeType = "text/plain",
                            text = "hello amber drop",
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, relayResp.status)

            // 2) Approval pending -> approval.pending & resolve -> approval.resolved
            state.upsertSession(
                SessionDto(
                    key = "amber:run-ev-1",
                    subject = "发送周报",
                    state = "waiting",
                    waitReason = "permission",
                    updatedAt = state.clockEpochSeconds(),
                    pendingApproval = PendingApprovalDto(
                        toolCallId = "tc-ev-1",
                        tool = "send_email",
                        detail = "to: team@example.com",
                        highRisk = false,
                        riskLevel = "L2",
                        requiresLocalApproval = false,
                    ),
                ),
            )
            val resolveResp = client.post("/v2/approvals/tc-ev-1/resolve") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, resolveResp.status)

            // 3) Proactive card persisted -> proactive.whisper
            val delta = L1Outcome.PassedWithDelta(
                signalId = "sig_whisper_1",
                category = TriggerCategory.EXTERNAL_SENSOR,
                topicKey = "calendar:upcoming:1",
                title = "15 分钟后有评审会",
                deltaSummary = "产品评审会 18:00 即将开始",
            )
            val pushed = ProactiveRunResult.PushedAtL3(
                l1Delta = delta,
                l2Score = null,
                restraintVerdict = RestraintVerdict.AllowedToPush(
                    remainingDailyBudget = 5,
                    tier = 2,
                    silentDelivery = false,
                    urgency = ProactiveUrgency.NORMAL,
                ),
                card = OutboundCard(
                    title = "15 分钟后有评审会",
                    markdownBody = "**摘要**：18:00 产品评审会即将开始",
                ),
                receipt = null,
            )
            kernel.deliverProactiveCardToOwner(pushed)

            // Verify iPhone receives all 4 event types in order
            val eventsResp = json.decodeFromString<DeviceEventsResponse>(
                client.get("/v2/devices/self/events?sinceSeq=0&wait=0") {
                    header(HttpHeaders.Authorization, "Bearer $iosToken")
                }.bodyAsText(),
            )
            val types = eventsResp.events.map { it.type }
            assertEquals(
                listOf(
                    DeviceEventTypes.RELAY_CREATED,
                    DeviceEventTypes.APPROVAL_PENDING,
                    DeviceEventTypes.APPROVAL_RESOLVED,
                    DeviceEventTypes.PROACTIVE_WHISPER,
                ),
                types,
            )
            val whisper = eventsResp.events.last()
            assertEquals("sig_whisper_1", whisper.entityId)
            assertEquals("15 分钟后有评审会", whisper.payload?.get("title")?.jsonPrimitive?.content)
        } finally {
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun unifiedRoundtripCreateSsePassThroughValidationAndReturnResultForceFalse() = testApplication {
        val state = CloudGatewayState(tempDir("handoff-roundtrip"))
        val (iosId, iosToken) = pairDevice(state, "ios", "iPhone 18")
        val (androidId, androidToken) = pairDevice(state, "android", "小米 15")
        application { configureCloudGateway(state) }

        val rtId = "rt_9f3c7d2a1b4e4f8ea2b1c3d4e5f60718"
        val createResp = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    HandoffCreateRequest(
                        kind = "continue",
                        roundtripId = "  $rtId  ",
                        autoReturn = true,
                        host = "local",
                        sourceConversationId = "conv-iphone-1",
                        sourceDeviceName = "iPhone 18",
                        targetDeviceId = androidId,
                        summary = "帮我查一下明天北京天气",
                        pendingTask = "帮我查一下明天北京天气",
                        messages = listOf(HandoffRecentMessage("user", "帮我查一下明天北京天气")),
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, createResp.status)
        val created = json.decodeFromString<HandoffItem>(createResp.bodyAsText())
        assertEquals("continue", created.kind)
        assertEquals(rtId, created.roundtripId)
        assertTrue(created.autoReturn)
        assertEquals("conv-iphone-1", created.sourceConversationId)
        assertEquals(androidId, created.targetDeviceId)

        // Verify SSE /v2/devices/self/events, /v2/handoff/latest, and /v2/cross-device/inbox preserve roundtripId + autoReturn
        val eventsResp = json.decodeFromString<DeviceEventsResponse>(
            client.get("/v2/devices/self/events?sinceSeq=0&wait=0") {
                header(HttpHeaders.Authorization, "Bearer $androidToken")
            }.bodyAsText(),
        )
        val handoffEvent = eventsResp.events.single { it.type == DeviceEventTypes.HANDOFF_CREATED }
        val eventPayload = json.decodeFromString<HandoffItem>(handoffEvent.payload.toString())
        assertEquals(rtId, eventPayload.roundtripId)
        assertTrue(eventPayload.autoReturn)

        val sseResp = client.get("/v2/devices/self/events?sinceSeq=0&wait=0&format=sse") {
            header(HttpHeaders.Authorization, "Bearer $androidToken")
        }
        assertEquals(HttpStatusCode.OK, sseResp.status)
        val sseText = sseResp.bodyAsText()
        assertTrue(sseText.contains("\"roundtripId\":\"$rtId\""))
        assertTrue(sseText.contains("\"autoReturn\":true"))

        val latest = json.decodeFromString<HandoffListResponse>(
            client.get("/v2/handoff/latest") {
                header(HttpHeaders.Authorization, "Bearer $androidToken")
            }.bodyAsText(),
        )
        assertEquals(created, latest.items.single())

        val inbox = json.decodeFromString<CrossDeviceInboxResponse>(
            client.get("/v2/cross-device/inbox") {
                header(HttpHeaders.Authorization, "Bearer $androidToken")
            }.bodyAsText(),
        )
        assertEquals(created, inbox.handoffs.single())

        // Legacy conversationId satisfies autoReturn=true source requirement
        val compatResp = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    HandoffCreateRequest(
                        kind = "continue",
                        roundtripId = "r".repeat(128),
                        autoReturn = true,
                        conversationId = "legacy-conv-source",
                        targetDeviceId = androidId,
                        summary = "兼容字段校验",
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, compatResp.status)
        val compatItem = json.decodeFromString<HandoffItem>(compatResp.bodyAsText())
        assertEquals("legacy-conv-source", compatItem.sourceConversationId)
        assertEquals("r".repeat(128), compatItem.roundtripId)
        assertTrue(compatItem.autoReturn)

        // Blank roundtripId normalizes to null
        val blankRtResp = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    HandoffCreateRequest(
                        kind = "continue",
                        roundtripId = "   ",
                        autoReturn = true,
                        sourceConversationId = "conv-iphone-1",
                        targetDeviceId = androidId,
                        summary = "无 roundtripId 的自动往返",
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, blankRtResp.status)
        assertNull(json.decodeFromString<HandoffItem>(blankRtResp.bodyAsText()).roundtripId)

        // Validation errors for autoReturn=true and roundtripId constraints
        val validBase = HandoffCreateRequest(
            kind = "continue",
            roundtripId = rtId,
            autoReturn = true,
            sourceConversationId = "conv-iphone-1",
            targetDeviceId = androidId,
            summary = "测试校验",
        )
        val invalidCases = listOf(
            validBase.copy(targetDeviceId = null) to "missing_roundtrip_target",
            validBase.copy(targetDeviceId = "   ") to "missing_roundtrip_target",
            validBase.copy(sourceConversationId = null, conversationId = null) to "missing_roundtrip_source",
            validBase.copy(sourceConversationId = "  ", conversationId = " ") to "missing_roundtrip_source",
            validBase.copy(roundtripId = "r".repeat(129)) to "invalid_roundtrip_id",
            validBase.copy(roundtripId = "rt_bad\u0000id") to "invalid_roundtrip_id",
            validBase.copy(roundtripId = "rt_bad\nid") to "invalid_roundtrip_id",
            validBase.copy(roundtripId = "rt_bad\u200Bid") to "invalid_roundtrip_id",
        )
        for ((invalidReq, expectedError) in invalidCases) {
            val resp = client.post("/v2/handoff") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(invalidReq))
            }
            assertEquals(HttpStatusCode.BadRequest, resp.status, expectedError)
            assertEquals(
                expectedError,
                json.parseToJsonElement(resp.bodyAsText()).jsonObject["error"]?.jsonPrimitive?.content,
            )
        }

        // return_result unconditionally forces autoReturn = false even when request passes autoReturn = true
        val returnResp = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $androidToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    HandoffCreateRequest(
                        kind = "return_result",
                        roundtripId = rtId,
                        autoReturn = true,
                        host = "local",
                        sourceConversationId = "conv-xiaomi-1",
                        sourceDeviceName = "小米 15",
                        targetDeviceId = iosId,
                        targetConversationId = "conv-iphone-1",
                        summary = "明天北京晴，12~22°C",
                        messages = listOf(HandoffRecentMessage("assistant", "明天北京晴，12~22°C")),
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, returnResp.status)
        val returned = json.decodeFromString<HandoffItem>(returnResp.bodyAsText())
        assertEquals("return_result", returned.kind)
        assertEquals(rtId, returned.roundtripId)
        assertFalse(returned.autoReturn, "Server must unconditionally force autoReturn=false for return_result")

        val iosEvents = json.decodeFromString<DeviceEventsResponse>(
            client.get("/v2/devices/self/events?sinceSeq=0&wait=0") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
            }.bodyAsText(),
        )
        val returnEvtPayload = assertNotNull(iosEvents.events.single { it.type == DeviceEventTypes.HANDOFF_CREATED }.payload)
        assertEquals(JsonPrimitive(rtId), returnEvtPayload["roundtripId"])
        assertEquals(JsonPrimitive(false), returnEvtPayload["autoReturn"])
    }

    @Test
    fun unifiedRoundtripZeroBodyPushCopyAndLegacyBackwardCompatibility() = testApplication {
        val pushedPayloads = CopyOnWriteArrayList<PushMessagePayload>()
        val wakeupPayload = CompletableDeferred<PushMessagePayload>()
        val state = CloudGatewayState(
            dataDir = tempDir("handoff-roundtrip-push"),
            pushSender = PushSender { payload ->
                pushedPayloads += payload
                if (payload.category == ApnsPushSender.HANDOFF_WAKEUP_CATEGORY) wakeupPayload.complete(payload)
                Result.success(Unit)
            },
        )
        val (iosId, iosToken) = pairDevice(state, "ios", "iPhone 18")
        val (androidId, androidToken) = pairDevice(state, "android", "小米 15")
        val (harmonyId, _) = pairDevice(state, "harmony", "Mate 70")

        state.registerPushToken(
            state.findDeviceById(iosId)!!,
            "11223344556677889900aabbccddeeff",
            "production",
            provider = CompositePushSender.PROVIDER_APNS,
        )
        state.registerPushToken(
            state.findDeviceById(androidId)!!,
            "fcm_token_xiaomi_15_roundtrip_test",
            null,
            provider = CompositePushSender.PROVIDER_FCM,
        )
        state.registerPushToken(
            state.findDeviceById(harmonyId)!!,
            "hms_token_mate_70_roundtrip_test",
            null,
            provider = CompositePushSender.PROVIDER_HMS,
        )

        application { configureCloudGateway(state) }

        val rsaKeyPair = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        val rsaPem = "-----BEGIN PRIVATE KEY-----\n" +
            Base64.getEncoder().encodeToString(rsaKeyPair.private.encoded) +
            "\n-----END PRIVATE KEY-----"
        val fcmSender = FcmPushSender(
            config = FcmConfig(projectId = "test-proj", clientEmail = "test@example.com", privateKeyPem = rsaPem),
            gatewayId = state.identity.id,
        )
        val hmsSender = HmsPushSender(
            config = HmsConfig(projectId = "test-hms", keyId = "kid", subAccount = "sub", privateKeyPem = rsaPem),
        )

        val roundtripId = "rt_push_001"
        val privateSummary = "机密摘要_PRIVATE_SUMMARY"
        val privateTask = "机密任务_PRIVATE_TASK"
        val privateQuestion = "机密提问_PRIVATE_QUESTION"
        val privateReply = "机密回复_PRIVATE_REPLY"
        val privateFilename = "PRIVATE_ATTACHMENT.txt"
        val privateContents = listOf(privateSummary, privateTask, privateQuestion, privateReply, privateFilename)
        val relayResp = client.post("/v2/relay/items") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    RelayItemCreateRequest(
                        kind = "file",
                        mimeType = "text/plain",
                        text = "Test attachment",
                        filename = privateFilename,
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, relayResp.status)
        val relay = json.decodeFromString<RelayItemMetadata>(relayResp.bodyAsText())
        val attachments = listOf(HandoffMessageAttachment(relay.id, "text/plain", privateFilename))

        val newMessage = HandoffCreateRequest(
            kind = "continue",
            roundtripId = roundtripId,
            autoReturn = true,
            sourceConversationId = "conv-ios-push",
            summary = privateSummary,
            pendingTask = privateTask,
            messages = listOf(HandoffRecentMessage("user", privateQuestion, attachments)),
        )
        suspend fun pushRoundtripTo(targetId: String): PushMessagePayload {
            val response = client.post("/v2/handoff") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(newMessage.copy(targetDeviceId = targetId)))
            }
            assertEquals(HttpStatusCode.Created, response.status)
            val item = json.decodeFromString<HandoffItem>(response.bodyAsText())
            assertEquals(attachments, item.messages.single().attachments)
            return pushedPayloads.single { it.deviceId == targetId && it.handoffId == item.id }
        }

        val androidPush = pushRoundtripTo(androidId)
        val fcmJson = fcmSender.buildFcmPayloadJson(androidPush, androidPush.pushToken)
        val fcmMessage = json.parseToJsonElement(fcmJson).jsonObject.getValue("message").jsonObject
        val fcmData = fcmMessage.getValue("data").jsonObject
        assertNull(fcmMessage["notification"])
        assertEquals(JsonPrimitive(roundtripId), fcmData["roundtrip_id"])
        assertEquals(JsonPrimitive("来自 iPhone 18 的消息"), fcmData["title"])
        assertEquals(JsonPrimitive("点击查看并自动回复"), fcmData["body"])

        val harmonyPayload = pushRoundtripTo(harmonyId)
        val hmsJson = hmsSender.buildHmsPayloadJson(harmonyPayload, harmonyPayload.pushToken)
        val hmsNotification = json.parseToJsonElement(hmsJson).jsonObject.getValue("payload").jsonObject
            .getValue("notification").jsonObject
        val hmsClickData = hmsNotification.getValue("clickAction").jsonObject.getValue("data").jsonPrimitive.content
        assertEquals(JsonPrimitive(roundtripId), json.parseToJsonElement(hmsClickData).jsonObject["roundtripId"])
        assertEquals(JsonPrimitive("来自 iPhone 18 的消息"), hmsNotification["title"])
        assertEquals(JsonPrimitive("点击查看并自动回复"), hmsNotification["body"])

        val returnResp = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $androidToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    HandoffCreateRequest(
                        kind = "return_result",
                        roundtripId = roundtripId,
                        autoReturn = true,
                        sourceConversationId = "conv-xiaomi-push",
                        targetDeviceId = iosId,
                        targetConversationId = "conv-ios-push",
                        summary = privateSummary,
                        messages = listOf(HandoffRecentMessage("assistant", privateReply, attachments)),
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, returnResp.status)
        val returnItem = json.decodeFromString<HandoffItem>(returnResp.bodyAsText())
        assertFalse(returnItem.autoReturn)
        assertEquals(attachments, returnItem.messages.single().attachments)

        val iosAlertPush = pushedPayloads.single { it.deviceId == iosId && it.category == null && it.handoffId == returnItem.id }
        val iosWakeupPush = withTimeout(3_000L) { wakeupPayload.await() }
        assertEquals(iosId, iosWakeupPush.deviceId)
        assertEquals(returnItem.id, iosWakeupPush.handoffId)

        val apnsBodies = CopyOnWriteArrayList<String>()
        HttpClient(MockEngine { request ->
            apnsBodies += (request.body as TextContent).text
            respond("", HttpStatusCode.OK)
        }).use { apnsHttp ->
            val ecKey = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }
                .generateKeyPair().private.encoded
            val ecPem = "-----BEGIN PRIVATE KEY-----\n${Base64.getEncoder().encodeToString(ecKey)}\n-----END PRIVATE KEY-----"
            val apnsSender = ApnsPushSender(
                config = ApnsConfig("test-key", "test-team", "app.amber.ios", ecPem),
                deviceLookup = state::findDeviceById,
                httpClient = apnsHttp,
            )
            apnsSender.send(iosAlertPush).getOrThrow()
            apnsSender.send(iosWakeupPush).getOrThrow()
        }
        val (alert, wakeup) = apnsBodies.map { json.parseToJsonElement(it).jsonObject }
        assertEquals(JsonPrimitive(roundtripId), alert["roundtripId"])
        val alertCopy = alert.getValue("aps").jsonObject.getValue("alert").jsonObject
        assertEquals(JsonPrimitive("来自 小米 15 的回复"), alertCopy["title"])
        assertEquals(JsonPrimitive("已带回原对话，点击查看"), alertCopy["body"])
        assertEquals(JsonPrimitive(roundtripId), wakeup["roundtripId"])
        assertEquals(setOf("content-available"), wakeup.getValue("aps").jsonObject.keys)
        for (wireBody in listOf(fcmJson, hmsJson) + apnsBodies) {
            for (privateContent in privateContents) {
                assertFalse(wireBody.contains(privateContent), "A push included private handoff data")
            }
        }

        // 3) Legacy request without roundtripId / autoReturn / sourceConversationId remains 100% backward compatible
        val legacySecret = "旧接力机密_LEGACY_789"
        val legacyResp = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody("""{"summary":"$legacySecret","targetDeviceId":"$androidId"}""")
        }
        assertEquals(HttpStatusCode.Created, legacyResp.status)
        val legacyItem = json.decodeFromString<HandoffItem>(legacyResp.bodyAsText())
        assertEquals("continue", legacyItem.kind)
        assertNull(legacyItem.roundtripId)
        assertFalse(legacyItem.autoReturn)

        val legacyPush = pushedPayloads.single { it.deviceId == androidId && it.handoffId == legacyItem.id }
        assertEquals("来自 iPhone 18 的对话接力", legacyPush.title)
        assertEquals("点击继续对话", legacyPush.body)
        assertNull(legacyPush.roundtripId)
        assertFalse(legacyPush.title.contains(legacySecret))
        assertFalse(legacyPush.body.contains(legacySecret))
    }
}
