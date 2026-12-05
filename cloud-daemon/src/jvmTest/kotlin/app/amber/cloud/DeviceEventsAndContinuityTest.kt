package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.channel.OutboundCard
import app.amber.cloud.gateway.ApprovalResolveRequest
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.DeviceEventBus
import app.amber.cloud.gateway.DeviceEventTypes
import app.amber.cloud.gateway.DeviceEventsResponse
import app.amber.cloud.gateway.DeviceSessionCheckpoint
import app.amber.cloud.gateway.DeviceSessionCheckpointPutRequest
import app.amber.cloud.gateway.DeviceSessionCheckpointsResponse
import app.amber.cloud.gateway.HandoffArtifactRef
import app.amber.cloud.gateway.HandoffContinuityPacket
import app.amber.cloud.gateway.HandoffCreateRequest
import app.amber.cloud.gateway.HandoffItem
import app.amber.cloud.gateway.HandoffListResponse
import app.amber.cloud.gateway.HandoffMessageAttachment
import app.amber.cloud.gateway.HandoffRecentMessage
import app.amber.cloud.gateway.HandoffToolSummary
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
import io.ktor.http.contentType
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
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
}
