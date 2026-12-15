package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.gateway.AgentCentricApi
import app.amber.cloud.gateway.ApprovalResolveRequest
import app.amber.cloud.gateway.ApprovalResolveResponse
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.CompositePushSender
import app.amber.cloud.gateway.PushSender
import app.amber.cloud.gateway.CrossDeviceEventBus
import app.amber.cloud.gateway.DeviceApprovalReportRequest
import app.amber.cloud.gateway.DeviceCallResultRequest
import app.amber.cloud.gateway.DeviceCapabilitiesRequest
import app.amber.cloud.gateway.DeviceContextSnapshotStore
import app.amber.cloud.gateway.EventReplayResult
import app.amber.cloud.gateway.HandoffCreateRequest
import app.amber.cloud.gateway.HandoffDeleteResponse
import app.amber.cloud.gateway.HandoffItem
import app.amber.cloud.gateway.HandoffListResponse
import app.amber.cloud.gateway.HandoffRecentMessage
import app.amber.cloud.gateway.PendingApprovalDto
import app.amber.cloud.gateway.PendingApprovalsResponse
import app.amber.cloud.gateway.RelayItemFull
import app.amber.cloud.gateway.RelayItemListResponse
import app.amber.cloud.gateway.SessionDto
import app.amber.cloud.gateway.SyncTodoItem
import app.amber.cloud.gateway.TodoBatchRequestDto
import app.amber.cloud.gateway.TodoBatchResponseDto
import app.amber.cloud.gateway.TodoListResponseDto
import app.amber.cloud.gateway.TodoSyncStore
import app.amber.cloud.gateway.configureCloudGateway
import app.amber.cloud.orchestration.CloudPrincipal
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
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class Wave2CrossDeviceTest {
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
    fun questionFromNativeCloudWorkerSettlesThroughAnotherDevice() = testApplication {
        val dir = tempDir("w2-worker-question")
        val kernel = CloudAgentKernel(dir, CloudModelClient { messages, tools ->
            val tool = when {
                tools.any { it.name == "dispatch_work" } -> UIMessagePart.Tool("dispatch", "dispatch_work",
                    """{"tasks":[{"task_key":"question","title":"选择环境","brief":"先确认目标环境"}]}""")
                tools.any { it.name == "ask_user" } && messages.none { message -> message.getTools().any { it.toolCallId == "question-1" } } ->
                    UIMessagePart.Tool("question-1", "ask_user", """{"question":"选哪个环境？","options":["测试","生产"]}""")
                tools.any { it.name == "task_finish" } -> {
                    val answer = messages.flatMap { it.getTools() }.single { it.toolCallId == "question-1" }.output
                        .filterIsInstance<UIMessagePart.Text>().joinToString { it.text }
                    check(json.parseToJsonElement(answer).jsonObject.getValue("answer").jsonPrimitive.content == "测试")
                    UIMessagePart.Tool("finish", "task_finish", """{"outcome":"completed","summary":"已选测试环境","artifacts":[]}""")
                }
                else -> null
            }
            if (tool == null) UIMessage.assistant("{}") else UIMessage.assistant("").copy(parts = listOf(tool))
        }, masterSecretOverride = "wave2-test")
        try {
            val state = kernel.gatewayState
            val (_, ownerToken) = pairDevice(state, "ios", "iPhone")
            val (_, responderToken) = pairDevice(state, "macos", "Mac")
            application { configureCloudGateway(state, agentApi = AgentCentricApi(kernel)) }
            val submitted = client.post("/v2/dialogue/messages") {
                header(HttpHeaders.Authorization, "Bearer $ownerToken")
                contentType(ContentType.Application.Json)
                setBody("""{"requestId":"ask-worker","text":"帮我选择目标环境"}""")
            }
            assertEquals(HttpStatusCode.Accepted, submitted.status)
            suspend fun pending() = json.decodeFromString<PendingApprovalsResponse>(client.get("/v2/approvals/pending") {
                header(HttpHeaders.Authorization, "Bearer $responderToken")
            }.bodyAsText()).items.singleOrNull { it.kind == "ask_user" }
            val item = withTimeout(8_000) {
                var match = pending()
                while (match == null) {
                    delay(25)
                    match = pending()
                }
                match
            }
            assertEquals(listOf("测试", "生产"), item.options)
            val result = client.post("/v2/approvals/${item.id}/resolve") {
                header(HttpHeaders.Authorization, "Bearer $responderToken")
                contentType(ContentType.Application.Json)
                setBody("""{"decision":"answer","answer":"测试"}""")
            }
            assertEquals(HttpStatusCode.OK, result.status)
            assertEquals("answered", json.decodeFromString<ApprovalResolveResponse>(result.bodyAsText()).status)
            assertEquals(null, pending())
            withTimeout(8_000) { kernel.router.awaitIdle(includeWorkers = true) }
            val page = kernel.orchestrationStore.dialogue.page(0, 100).items
            assertTrue(page.any { it.approvalId == item.id && it.toolCallId == item.toolCallId && it.outcome == "approval_answered" })
            assertTrue(page.any { it.text.contains("已选测试环境") })
        } finally {
            kernel.orchestrationStore.listWorkItems().filter { !it.state.isTerminal }.forEach {
                kernel.orchestrationKernel.cancelWorkItem(CloudPrincipal.OwnerUser("test", "app"), it.workItemId)
            }
            kernel.nativeDialogue.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            kernel.supertagStore.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun approveAnywhereCoversToolApprovalAskUserIdempotencyAndLocalGuard() = testApplication {
        var nowSec = 1_765_000_000.0
        val state = CloudGatewayState(tempDir("w2-approve"), clockEpochSeconds = { nowSec })
        val (iosId, iosToken) = pairDevice(state, "ios", "iPhone 18")
        val (_, macToken) = pairDevice(state, "macos", "Studio Mac")

        val decidedCalls = mutableListOf<Triple<String, String, Boolean>>()
        state.registerDecisionListener { sessionKey, toolCallId, allow ->
            decidedCalls += Triple(sessionKey, toolCallId, allow)
            state.getSession(sessionKey)?.let {
                state.upsertSession(it.copy(state = "completed", pendingApproval = null))
            }
            true
        }

        // 1) Ordinary L2 tool approval
        state.upsertSession(
            SessionDto(
                key = "amber:run-1",
                subject = "发邮件草稿",
                state = "waiting",
                waitReason = "permission",
                updatedAt = nowSec,
                pendingApproval = PendingApprovalDto(
                    toolCallId = "tc-1",
                    tool = "send_draft",
                    detail = "{\"to\":\"alice@example.com\"}",
                    highRisk = false,
                    riskLevel = "L2",
                    requiresLocalApproval = false,
                ),
            ),
        )
        // 2) Local-only L3 approval (must reject remote approve)
        state.upsertSession(
            SessionDto(
                key = "amber:run-local",
                subject = "删本地文件",
                state = "waiting",
                waitReason = "permission",
                updatedAt = nowSec + 1,
                pendingApproval = PendingApprovalDto(
                    toolCallId = "tc-local",
                    tool = "local_shell",
                    detail = "rm -rf /tmp/x",
                    highRisk = true,
                    riskLevel = "L3",
                    targetDevice = "Studio Mac",
                    requiresLocalApproval = true,
                ),
            ),
        )
        // 3) ask_user item
        var answeredText: String? = null
        val askItem = state.registerPendingAskUser(
            CloudGatewayState.PendingAskUserRecord(
                id = "ask-1",
                sessionId = "amber:run-ask",
                workItemId = "wi-ask",
                toolCallId = "ask-call-1",
                detail = "请选择发布环境",
                question = "发到测试还是生产？",
                options = listOf("测试", "生产"),
                sourceDeviceId = iosId,
                sourcePlatform = "ios",
                createdAtMs = (nowSec * 1_000).toLong(),
                onAnswer = { _, answer, _, _ -> answeredText = answer; true },
            ),
        )

        application { configureCloudGateway(state) }

        val listResp = client.get("/v2/approvals/pending") {
            header(HttpHeaders.Authorization, "Bearer $macToken")
        }
        assertEquals(HttpStatusCode.OK, listResp.status)
        val pending = json.decodeFromString<PendingApprovalsResponse>(listResp.bodyAsText())
        assertEquals(3, pending.items.size)
        val toolItem = pending.items.first { it.toolCallId == "tc-1" }
        val localItem = pending.items.first { it.toolCallId == "tc-local" }
        assertTrue(pending.items.any { it.id == askItem.id && it.kind == "ask_user" && it.options == listOf("测试", "生产") })

        // Explicitly local-only sessions still require target confirmation, but can be denied.
        val localApproveNoBio = client.post("/v2/approvals/${localItem.id}/resolve") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            header("X-Amber-Trusted-Foreground", "true")
            contentType(ContentType.Application.Json)
            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
        }
        assertEquals(HttpStatusCode.Forbidden, localApproveNoBio.status)
        assertEquals("true", json.parseToJsonElement(localApproveNoBio.bodyAsText()).jsonObject["requiresLocalApproval"]?.jsonPrimitive?.content)

        val localApproveSelfDeclared = client.post("/v2/approvals/${localItem.id}/resolve") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            header("X-Amber-Trusted-Foreground", "true")
            header("X-Amber-Biometric-Verified", "true")
            contentType(ContentType.Application.Json)
            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve", trustedForeground = true, biometricVerified = true)))
        }
        assertEquals(HttpStatusCode.Forbidden, localApproveSelfDeclared.status)
        val localErr = json.parseToJsonElement(localApproveSelfDeclared.bodyAsText()).jsonObject
        assertEquals("requires_local_approval", localErr["code"]?.jsonPrimitive?.content)
        assertEquals(true, localErr["requiresLocalApproval"]?.jsonPrimitive?.booleanOrNull)

        val localDeny = client.post("/v2/approvals/${localItem.id}/resolve") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody(json.encodeToString(ApprovalResolveRequest(decision = "deny")))
        }
        assertEquals(HttpStatusCode.OK, localDeny.status)
        assertEquals("denied", json.decodeFromString<ApprovalResolveResponse>(localDeny.bodyAsText()).status)

        // Ordinary tool approval succeeds and replay is idempotent (already_resolved)
        val okApprove = client.post("/v2/approvals/${toolItem.id}/resolve") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            header("X-Amber-Trusted-Foreground", "true")
            contentType(ContentType.Application.Json)
            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve", actorDeviceId = iosId, actorPlatform = "ios")))
        }
        assertEquals(HttpStatusCode.OK, okApprove.status)
        val okBody = json.decodeFromString<ApprovalResolveResponse>(okApprove.bodyAsText())
        assertEquals("approved", okBody.status)
        assertEquals(2, decidedCalls.size)

        val replay = client.post("/v2/approvals/${toolItem.id}/resolve") {
            header(HttpHeaders.Authorization, "Bearer $macToken")
            contentType(ContentType.Application.Json)
            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
        }
        assertEquals(HttpStatusCode.OK, replay.status)
        assertEquals("already_resolved", json.decodeFromString<ApprovalResolveResponse>(replay.bodyAsText()).status)

        // Resolve ask_user with answer
        val ansResp = client.post("/v2/approvals/${askItem.id}/resolve") {
            header(HttpHeaders.Authorization, "Bearer $macToken")
            contentType(ContentType.Application.Json)
            setBody(json.encodeToString(ApprovalResolveRequest(decision = "answer", answer = "测试")))
        }
        assertEquals(HttpStatusCode.OK, ansResp.status)
        assertEquals("answered", json.decodeFromString<ApprovalResolveResponse>(ansResp.bodyAsText()).status)
        assertEquals("测试", answeredText)

        // /v1/amber/board remains backward compatible
        val boardResp = client.get("/v1/amber/board") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
        }
        assertEquals(HttpStatusCode.OK, boardResp.status)
    }

    @Test
    fun fourPlatformLiveDeviceContextAndSmartActivePushRouting() = testApplication {
        var nowSec = 1_765_000_000.0
        val dir = tempDir("w2-live-ctx")
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec })
        val sent = java.util.concurrent.CopyOnWriteArrayList<String>()
        state.pushSender = CompositePushSender(apns = PushSender { sent += it.deviceId; Result.success(Unit) })
        val (iosActiveId, iosActiveToken) = pairDevice(state, "ios", "Active iPhone")
        val (iosBgId, iosBgToken) = pairDevice(state, "ios", "Pocket iPad")
        val (_, androidToken) = pairDevice(state, "android", "Xiaomi Phone")
        val (_, harmonyToken) = pairDevice(state, "harmony", "Huawei Pura")

        val devices = state.loadDevicesStrict()
        val iosActive = devices.first { it.id == iosActiveId }
        val iosBg = devices.first { it.id == iosBgId }
        state.registerPushToken(iosActive, "tok_active_11111111", "production")
        state.registerPushToken(iosBg, "tok_bg_22222222", "production")

        val nowMs = (nowSec * 1_000).toLong()
        // Active iPhone reports active foreground
        val putActive = state.deviceContextStore.putRawJson(
            iosActive,
            """{"capturedAtEpochMs":$nowMs,"platform":"ios","foregroundState":"active","batteryPercent":82,"charging":true,"networkType":"wifi","lastActiveAtMs":$nowMs,"activeSummary":"正在查看会议日程"}""".toByteArray(),
            nowEpochMs = nowMs,
        )
        assertTrue(putActive is app.amber.cloud.gateway.DeviceContextSnapshotStore.PutResult.Stored)

        // Pocket iPad reports background
        val putBg = state.deviceContextStore.putRawJson(
            iosBg,
            """{"capturedAtEpochMs":$nowMs,"platform":"ios","foregroundState":"background","batteryPercent":45,"charging":false,"networkType":"cellular"}""".toByteArray(),
            nowEpochMs = nowMs,
        )
        assertTrue(putBg is app.amber.cloud.gateway.DeviceContextSnapshotStore.PutResult.Stored)

        // Android & Harmony are now permitted to write live context snapshots too!
        val androidDev = state.loadDevicesStrict().first { it.platform == "android" }
        val harmonyDev = state.loadDevicesStrict().first { it.platform == "harmony" }
        assertTrue(
            state.deviceContextStore.putRawJson(
                androidDev,
                """{"capturedAtEpochMs":$nowMs,"platform":"android","foregroundState":"active","batteryPercent":66,"networkType":"wifi"}""".toByteArray(),
                nowEpochMs = nowMs,
            ) is app.amber.cloud.gateway.DeviceContextSnapshotStore.PutResult.Stored,
        )
        assertTrue(
            state.deviceContextStore.putRawJson(
                harmonyDev,
                """{"capturedAtEpochMs":$nowMs,"platform":"harmony","foregroundState":"locked","batteryPercent":90,"networkType":"cellular"}""".toByteArray(),
                nowEpochMs = nowMs,
            ) is app.amber.cloud.gateway.DeviceContextSnapshotStore.PutResult.Stored,
        )

        // Prompt summary contains all devices cleanly
        val promptSummary = state.deviceContextStore.formatLivePresencePromptSummary(state.loadDevicesStrict(), nowEpochMs = nowMs)
        assertNotNull(promptSummary)
        assertTrue(promptSummary.contains("Active iPhone (ios)"))
        assertTrue(promptSummary.contains("Xiaomi Phone (android)"))
        assertTrue(promptSummary.contains("Huawei Pura (harmony)"))

        state.deviceContextStore.putRawJson(
            iosBg,
            """{"capturedAtEpochMs":${nowMs - 1000},"platform":"ios","foregroundState":"active"}""".toByteArray(),
            nowEpochMs = nowMs,
        )
        val retained = state.deviceContextStore.read(iosBgId, nowMs) as DeviceContextSnapshotStore.ReadResult.Active
        assertEquals("background", retained.snapshot.foregroundState)

        // Smart push routing: non-urgent targets ONLY active push-capable device within 5 min
        val smartTargets = state.selectPushTargetDevices(state.loadDevicesStrict(), nowMs = nowMs + 60_000L, urgent = false)
        assertEquals(listOf(iosActiveId), smartTargets.map { it.id })

        // Urgent push broadcasts to ALL push-capable devices
        val urgentTargets = state.selectPushTargetDevices(state.loadDevicesStrict(), nowMs = nowMs + 60_000L, urgent = true)
        assertEquals(setOf(iosActiveId, iosBgId), urgentTargets.map { it.id }.toSet())

        // After 6 minutes without refresh, smart push falls back to all devices
        val fallbackTargets = state.selectPushTargetDevices(state.loadDevicesStrict(), nowMs = nowMs + 360_000L, urgent = false)
        assertEquals(setOf(iosActiveId, iosBgId), fallbackTargets.map { it.id }.toSet())

        // Only the Android device is active in this subset, but FCM is not configured.
        assertEquals(200, state.registerPushToken(androidDev, "android_token", null, "fcm").first)
        state.sendToPairedDevices("test", filterDevice = { it.id != iosActiveId }) {
            state.buildCloudReplyPushPayload(it, null, "test")
        }
        assertEquals(listOf(iosBgId), sent.toList())

        // Silence unused token warning by checking Android/Harmony tokens are valid
        assertTrue(iosActiveToken.isNotEmpty() && iosBgToken.isNotEmpty() && androidToken.isNotEmpty() && harmonyToken.isNotEmpty())
    }

    @Test
    fun todoIncrementalSyncLwwAndSoftDelete() = testApplication {
        var nowSec = 1_765_000_000.0
        val dir = tempDir("w2-todos")
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec })
        val (iosId, iosToken) = pairDevice(state, "ios", "iPhone")
        val (macId, macToken) = pairDevice(state, "macos", "Mac")

        application { configureCloudGateway(state) }

        val batch1 = client.post("/v2/todos/batch") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    TodoBatchRequestDto(
                        items = listOf(
                            SyncTodoItem(id = "t1", title = "买咖啡", status = "open", updatedAtMs = 1_000L),
                            SyncTodoItem(id = "t2", title = "写周报", status = "open", updatedAtMs = 1_500L),
                        ),
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.OK, batch1.status)
        val b1 = json.decodeFromString<TodoBatchResponseDto>(batch1.bodyAsText())
        assertEquals(2, b1.mergedCount)
        assertEquals(iosId, b1.items.first { it.id == "t1" }.sourceDeviceId)

        // Even a slow client writing during the same server clock tick advances the cursor.

        // Mac sends stale update for t1 (ignored) and newer soft-delete for t2 (applied)
        val batch2 = client.post("/v2/todos/batch") {
            header(HttpHeaders.Authorization, "Bearer $macToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    TodoBatchRequestDto(
                        items = listOf(
                            SyncTodoItem(id = "t1", title = "旧标题", status = "done", updatedAtMs = 900L),
                            SyncTodoItem(id = "t2", title = "写周报", status = "done", updatedAtMs = 2_000L, deletedAtMs = 2_100L),
                            SyncTodoItem(id = "t3", title = "落后时钟新建", updatedAtMs = 500L),
                        ),
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.OK, batch2.status)
        val b2 = json.decodeFromString<TodoBatchResponseDto>(batch2.bodyAsText())
        assertEquals(2, b2.mergedCount)
        assertEquals("买咖啡", b2.items.first { it.id == "t1" }.title)
        assertEquals(2_100L, b2.items.first { it.id == "t2" }.deletedAtMs)
        assertEquals(macId, b2.items.first { it.id == "t2" }.sourceDeviceId)

        val incResp = client.get("/v2/todos?since=${b1.serverTimeMs}") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
        }
        assertEquals(HttpStatusCode.OK, incResp.status)
        val inc = json.decodeFromString<TodoListResponseDto>(incResp.bodyAsText())
        assertEquals(listOf("t2", "t3"), inc.items.map { it.id })
        val restarted = TodoSyncStore(state.todoSyncStore.storageFile, clockMs = { 1_000L })
        assertEquals(inc, restarted.listSince(b1.serverTimeMs))
    }

    @Test
    fun handoffAuthIsolationTtlAndRemoteScreenPeek() = testApplication {
        var nowSec = 1_765_000_000.0
        val state = CloudGatewayState(tempDir("w2-handoff"), clockEpochSeconds = { nowSec })
        val (iosId, iosToken) = pairDevice(state, "ios", "iPhone 18")
        val (macId, macToken) = pairDevice(state, "macos", "Studio Mac")
        val (androidId, androidToken) = pairDevice(state, "android", "Xiaomi M261DB")

        application { configureCloudGateway(state) }

        // 1) Handoff from iOS targeting Mac specifically
        val createResp = client.post("/v2/handoff") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    HandoffCreateRequest(
                        conversationId = "conv-99",
                        host = "cloud",
                        title = "排查性能",
                        summary = "已定位到渲染抖动，继续在 Mac 改代码",
                        recentMessages = listOf(HandoffRecentMessage(role = "user", text = "帮我看下列表卡顿")),
                        targetDeviceId = macId,
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.Created, createResp.status)
        val created = json.decodeFromString<HandoffItem>(createResp.bodyAsText())
        assertEquals(iosId, created.sourceDeviceId)
        assertEquals(created.createdAtMs + 900_000L, created.expiresAtMs)

        // Mac sees it; Android does NOT see it and CANNOT delete it
        val macList = json.decodeFromString<HandoffListResponse>(
            client.get("/v2/handoff/latest") { header(HttpHeaders.Authorization, "Bearer $macToken") }.bodyAsText(),
        )
        assertEquals(listOf(created.id), macList.items.map { it.id })

        val androidList = json.decodeFromString<HandoffListResponse>(
            client.get("/v2/handoff/latest") { header(HttpHeaders.Authorization, "Bearer $androidToken") }.bodyAsText(),
        )
        assertTrue(androidList.items.isEmpty())

        val androidDelete = client.delete("/v2/handoff/${created.id}") {
            header(HttpHeaders.Authorization, "Bearer $androidToken")
        }
        assertEquals(HttpStatusCode.NotFound, androidDelete.status)

        // Mac (target) can delete it
        val macDelete = client.delete("/v2/handoff/${created.id}") {
            header(HttpHeaders.Authorization, "Bearer $macToken")
        }
        assertEquals(HttpStatusCode.OK, macDelete.status)
        assertTrue(json.decodeFromString<HandoffDeleteResponse>(macDelete.bodyAsText()).deleted)

        // 2) Remote Screen Peek when Android is offline returns gentle offline status
        val offlinePeek = client.post("/v2/devices/screen-peek") {
            header(HttpHeaders.Authorization, "Bearer $iosToken")
            contentType(ContentType.Application.Json)
            setBody("{}")
        }
        assertEquals(HttpStatusCode.OK, offlinePeek.status)
        assertEquals("offline", json.parseToJsonElement(offlinePeek.bodyAsText()).jsonObject["status"]?.jsonPrimitive?.content)

        for (badBody in listOf("[]", "{", "{\"deviceId\":7}", "{\"maxEdgePx\":2049}", " ".repeat(4_097))) {
            val invalid = client.post("/v2/devices/screen-peek") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(badBody)
            }
            assertEquals(HttpStatusCode.BadRequest, invalid.status)
        }

        // Register Android capability & live poll, then test screen-peek roundtrip
        val capResp = client.put("/v2/devices/self/capabilities") {
            header(HttpHeaders.Authorization, "Bearer $androidToken")
            contentType(ContentType.Application.Json)
            setBody(
                json.encodeToString(
                    DeviceCapabilitiesRequest(
                        platform = "android",
                        protocol = "device-tool/1",
                        appVersion = "2.6.8",
                        tools = listOf("android_virtual_screen_screenshot"),
                        consent = mapOf("virtualScreen" to true),
                    ),
                ),
            )
        }
        assertEquals(HttpStatusCode.OK, capResp.status)
        // Touch pollCalls so device is marked live within grace window
        val androidDev = state.loadDevicesStrict().first { it.id == androidId }
        state.deviceToolMailbox.pollCalls(androidDev, waitSeconds = 0)

        for (body in listOf("{}", """{"uploadToRelay":true}""")) {
            val peekResp = coroutineScope {
                val peekJob = async {
                    client.post("/v2/devices/screen-peek") {
                        header(HttpHeaders.Authorization, "Bearer $iosToken")
                        contentType(ContentType.Application.Json)
                        setBody(body)
                    }
                }
                // Android returns a bounded inline image. The server creates the targeted relay.
                var queuedCallId: String? = null
                repeat(20) {
                    val polled = state.deviceToolMailbox.pollCalls(androidDev, waitSeconds = 0)
                    if (polled.isNotEmpty()) {
                        assertEquals("false", polled.first().args["uploadToRelay"]?.jsonPrimitive?.content)
                        queuedCallId = polled.first().callId
                        return@repeat
                    }
                    kotlinx.coroutines.delay(25)
                }
                assertNotNull(queuedCallId)
                state.deviceToolMailbox.submitResult(
                    androidDev,
                    queuedCallId!!,
                    DeviceCallResultRequest(
                        status = "ok",
                        result = buildJsonObject {
                            put("dataBase64", "AQID")
                            put("mimeType", "image/jpeg")
                        },
                    ),
                )
                peekJob.await()
            }
            assertEquals(HttpStatusCode.OK, peekResp.status)
            val peekJson = json.parseToJsonElement(peekResp.bodyAsText()).jsonObject
            assertEquals("ok", peekJson["status"]?.jsonPrimitive?.content)
            val relayId = assertNotNull(peekJson["relayId"]?.jsonPrimitive?.content)
            for (token in listOf(iosToken, androidToken)) {
                val relay = client.get("/v2/relay/items/$relayId") { header(HttpHeaders.Authorization, "Bearer $token") }
                assertEquals(HttpStatusCode.OK, relay.status)
                assertEquals(iosId, json.decodeFromString<RelayItemFull>(relay.bodyAsText()).targetDeviceId)
            }
            val unrelated = client.get("/v2/relay/items/$relayId") { header(HttpHeaders.Authorization, "Bearer $macToken") }
            assertEquals(HttpStatusCode.NotFound, unrelated.status)
            val inbox = client.get("/v2/relay/items?targetSelf=true") { header(HttpHeaders.Authorization, "Bearer $macToken") }
            assertTrue(json.decodeFromString<RelayItemListResponse>(inbox.bodyAsText()).items.isEmpty())
            assertFalse(peekJson["deviceName"]?.jsonPrimitive?.content.isNullOrBlank())
        }
    }

    @Test
    fun h03OwnerLocalSyncPublishesStatusOnlyEventAndRemoteApprovalResumesOnce() = testApplication {
        val dir = tempDir("h03-owner-sync")
        val state = CloudGatewayState(dir)
        try {
            val (macId, macToken) = pairDevice(state, "macos", "Studio Mac")
            val (iosId, iosToken) = pairDevice(state, "ios", "iPhone 18")
            val devices = state.loadDevicesStrict().associateBy { it.id }
            val macDev = devices.getValue(macId)
            val iosDev = devices.getValue(iosId)
            application { configureCloudGateway(state) }

            // 1) Mac reports an L3 approval and then syncs its own local approval back to cloud.
            val reportL3 = client.post("/v2/devices/self/approvals") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        DeviceApprovalReportRequest(
                            id = "mac-l3-sync",
                            toolCallId = "tc-l3-sync",
                            toolName = "terminal_exec",
                            detail = "rm -rf /tmp/demo",
                            riskLevel = "L3",
                            highRisk = true,
                            requiresLocalApproval = true,
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, reportL3.status)

            val selfSync = client.post("/v2/approvals/mac-l3-sync/resolve") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, selfSync.status)
            assertEquals("approved", json.decodeFromString<ApprovalResolveResponse>(selfSync.bodyAsText()).status)

            // Duplicate owner sync returns already_resolved and emits zero extra events.
            val dupSelfSync = client.post("/v2/approvals/mac-l3-sync/resolve") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, dupSelfSync.status)
            assertEquals("already_resolved", json.decodeFromString<ApprovalResolveResponse>(dupSelfSync.bodyAsText()).status)

            val macEventsAfterSync = (state.eventBus.replayAfter(macDev, 0L) as EventReplayResult.Events).events
            val iosEventsAfterSync = (state.eventBus.replayAfter(iosDev, 0L) as EventReplayResult.Events).events
            assertTrue(macEventsAfterSync.none { it.envelope.type == CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED })
            assertTrue(iosEventsAfterSync.none { it.envelope.type == CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED })

            val macStatusSync = macEventsAfterSync.filter { it.envelope.type == CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED }
            assertEquals(1, macStatusSync.size)
            val syncPayload = macStatusSync.single().envelope.payload.jsonObject
            assertEquals("mac-l3-sync", syncPayload["id"]?.jsonPrimitive?.content)
            assertEquals("approved", syncPayload["status"]?.jsonPrimitive?.content)
            assertEquals(macId, syncPayload["actorDeviceId"]?.jsonPrimitive?.content)
            assertEquals(macId, syncPayload["ownerDeviceId"]?.jsonPrimitive?.content)
            assertEquals(true, syncPayload["statusOnly"]?.jsonPrimitive?.booleanOrNull)
            assertEquals(true, syncPayload["localSync"]?.jsonPrimitive?.booleanOrNull)
            assertEquals("owner_local_sync", syncPayload["origin"]?.jsonPrimitive?.content)

            // 2) Independent remote approval from another authorized native App resumes Mac ONCE.
            val reportL2 = client.post("/v2/devices/self/approvals") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(
                    json.encodeToString(
                        DeviceApprovalReportRequest(
                            id = "mac-l2-remote",
                            toolCallId = "tc-l2-remote",
                            toolName = "workspace_file_write",
                            detail = "write draft",
                            riskLevel = "L2",
                            highRisk = false,
                            requiresLocalApproval = false,
                        ),
                    ),
                )
            }
            assertEquals(HttpStatusCode.Created, reportL2.status)

            val remoteApprove = client.post("/v2/approvals/mac-l2-remote/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, remoteApprove.status)
            assertEquals("approved", json.decodeFromString<ApprovalResolveResponse>(remoteApprove.bodyAsText()).status)

            val dupRemoteApprove = client.post("/v2/approvals/mac-l2-remote/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, dupRemoteApprove.status)
            assertEquals("already_resolved", json.decodeFromString<ApprovalResolveResponse>(dupRemoteApprove.bodyAsText()).status)

            val macResolved = (state.eventBus.replayAfter(macDev, 0L) as EventReplayResult.Events).events
                .filter { it.envelope.type == CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED }
            assertEquals(1, macResolved.size)
            val resolvedPayload = macResolved.single().envelope.payload.jsonObject
            assertEquals("mac-l2-remote", resolvedPayload["id"]?.jsonPrimitive?.content)
            assertEquals("approved", resolvedPayload["status"]?.jsonPrimitive?.content)
            assertEquals(iosId, resolvedPayload["actorDeviceId"]?.jsonPrimitive?.content)
            assertEquals(macId, resolvedPayload["ownerDeviceId"]?.jsonPrimitive?.content)
            assertEquals(false, resolvedPayload["statusOnly"]?.jsonPrimitive?.booleanOrNull)
            assertEquals("remote_decision", resolvedPayload["origin"]?.jsonPrimitive?.content)

            val question = client.post("/v2/devices/self/approvals") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody("""{"id":"mac-question","kind":"ask_user","question":"选哪个环境？"}""")
            }
            assertEquals(HttpStatusCode.Created, question.status)
            val answered = client.post("/v2/approvals/mac-question/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "answer", answer = "测试")))
            }
            assertEquals(HttpStatusCode.OK, answered.status)
            val event = (state.eventBus.replayAfter(macDev, 0L) as EventReplayResult.Events).events
                .single { it.envelope.eventId == "approval_resolved:mac-question:answered" }.envelope
            assertEquals("测试", state.resolveSseEvent(event, macDev)?.payload?.jsonObject?.get("answer")?.jsonPrimitive?.content)
            assertFalse(event.payload.jsonObject.containsKey("answer"))
            assertFalse(state.resolveSseEvent(event, iosDev)!!.payload.jsonObject.containsKey("answer"))
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun h03LegacyReplayOnlyResumesMacForAnIndependentActor() {
        val dir = tempDir("h03-legacy-replay")
        val state = CloudGatewayState(dir)
        try {
            val (macId, _) = pairDevice(state, "macos", "Studio Mac")
            val (iosId, _) = pairDevice(state, "ios", "iPhone 18")
            val devices = state.loadDevicesStrict().associateBy { it.id }
            val macDev = devices.getValue(macId)
            val iosDev = devices.getValue(iosId)

            // Simulate a legacy pre-hotfix `approval.resolved` persisted without statusOnly/ownerDeviceId
            state.eventBus.publish(
                type = CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED,
                payload = buildJsonObject {
                    put("id", "legacy-mac-l3")
                    put("status", "approved")
                    put("actorDeviceId", macId)
                    put("toolCallId", "tc-legacy")
                },
                eventId = "approval_resolved:legacy-mac-l3:approved",
            )
            // Old accepted L2 and L3 rows carry their risk and actual deciding device in the merge store.
            for ((id, risk) in listOf("legacy-remote-ok" to "L2", "legacy-remote-l3" to "L3")) {
                state.macMergeStore.reportDeviceApproval(macDev, DeviceApprovalReportRequest(
                    id = id, toolCallId = id, toolName = "workspace_file_write", riskLevel = risk,
                ), nowMs = 1).getOrThrow()
                state.macMergeStore.resolveDeviceApproval(id, "approved", iosId, null, null, nowMs = 2)
            }
            state.eventBus.publish(
                type = CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED,
                payload = buildJsonObject {
                    put("id", "legacy-remote-l3")
                    put("status", "approved")
                    put("actorDeviceId", iosId)
                },
            )
            // Also persist an independent remote approval from iOS
            state.eventBus.publish(
                type = CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED,
                payload = buildJsonObject {
                    put("id", "legacy-remote-ok")
                    put("status", "approved")
                    put("actorDeviceId", iosId)
                    put("toolCallId", "tc-remote")
                },
                eventId = "approval_resolved:legacy-remote-ok:approved",
            )

            state.eventBus.publish(
                type = CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED,
                payload = buildJsonObject {
                    put("id", "legacy-no-actor")
                    put("status", "approved")
                },
            )
            val macReplay = (state.eventBus.replayAfter(macDev, 0L) as EventReplayResult.Events).events
                .mapNotNull { state.resolveSseEvent(it.envelope, macDev) }
            assertEquals(listOf("legacy-remote-ok"), macReplay.filter { it.type == CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED }
                .map { it.payload.jsonObject["id"]?.jsonPrimitive?.content })
            assertEquals(listOf("legacy-mac-l3", "legacy-remote-l3", "legacy-no-actor"), macReplay.filter { it.type == CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED }
                .map { it.payload.jsonObject["id"]?.jsonPrimitive?.content })

            val iosReplay = (state.eventBus.replayAfter(iosDev, 0L) as EventReplayResult.Events).events
                .mapNotNull { state.resolveSseEvent(it.envelope, iosDev) }
            assertTrue(iosReplay.all { it.type == CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED })
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun untrustedL3RemainsPendingAcrossRoutesAndPreservesDenialAndOwnerSync() = testApplication {
        val dir = tempDir("untrusted-remote-l3")
        val nowSec = 1_765_000_000.0
        val state = CloudGatewayState(dir, clockEpochSeconds = { nowSec })
        try {
            val (iosId, iosToken) = pairDevice(state, "ios", "iPhone 18")
            val (macId, macToken) = pairDevice(state, "macos", "Studio Mac")
            val devices = state.loadDevicesStrict().associateBy { it.id }
            val macDev = devices.getValue(macId)
            val iosDev = devices.getValue(iosId)

            val decided = mutableListOf<Triple<String, String, Boolean>>()
            state.registerDecisionListener { sessionKey, toolCallId, allow ->
                decided += Triple(sessionKey, toolCallId, allow)
                state.getSession(sessionKey)?.let {
                    state.upsertSession(it.copy(state = "completed", pendingApproval = null))
                }
                true
            }
            state.upsertSession(
                SessionDto(
                    key = "amber:run-cloud-l3",
                    subject = "云端 L3 操作",
                    state = "waiting",
                    waitReason = "permission",
                    updatedAt = nowSec,
                    pendingApproval = PendingApprovalDto(
                        toolCallId = "tc-cloud-l3",
                        tool = "ssh_profile_create",
                        detail = "add ssh host",
                        highRisk = true,
                        riskLevel = "L3",
                        targetDevice = "cloud-daemon",
                        requiresLocalApproval = false,
                    ),
                ),
            )
            application { configureCloudGateway(state) }

            // 1) Cloud session L3: either an explicit false or an untrusted surface overrides positive flags.
            val cloudUnifiedId = CloudGatewayState.unifiedApprovalId("amber:run-cloud-l3", "tc-cloud-l3")
            for (path in listOf("/v2/approvals/$cloudUnifiedId/resolve", "/v1/amber/decision")) {
                suspend fun expectPending(
                    surface: String? = "app",
                    secondSurface: String? = null,
                    foregroundHeader: Boolean = true,
                    biometricHeader: Boolean = true,
                    foregroundBody: Boolean = true,
                    biometricBody: Boolean = true,
                ) {
                    val response = client.post(path) {
                        header(HttpHeaders.Authorization, "Bearer $iosToken")
                        surface?.let { header("X-Amber-Surface", it) }
                        secondSurface?.let { header("X-Amber-Surface", it) }
                        header("X-Amber-Trusted-Foreground", foregroundHeader.toString())
                        header("X-Amber-Biometric-Verified", biometricHeader.toString())
                        contentType(ContentType.Application.Json)
                        setBody("""{"decision":"approve","sessionKey":"amber:run-cloud-l3","toolCallId":"tc-cloud-l3","allow":true,"trustedForeground":$foregroundBody,"biometricVerified":$biometricBody}""")
                    }
                    assertEquals(HttpStatusCode.Forbidden, response.status)
                    val error = json.parseToJsonElement(response.bodyAsText()).jsonObject
                    assertEquals("remote_l3_approval_suspended", error["code"]?.jsonPrimitive?.content)
                    assertEquals(true, error["requiresLocalApproval"]?.jsonPrimitive?.booleanOrNull)
                    assertEquals("L3", error["riskLevel"]?.jsonPrimitive?.content)
                    assertTrue(error["error"]?.jsonPrimitive?.content.orEmpty().contains("暂挂"))
                    assertTrue(error["error"]?.jsonPrimitive?.content.orEmpty().contains("等待"))
                    assertEquals("tc-cloud-l3", state.getSession("amber:run-cloud-l3")?.pendingApproval?.toolCallId)
                    assertTrue(decided.isEmpty())
                }
                expectPending(surface = null)
                expectPending(secondSurface = "notification")
                expectPending(surface = "notification")
                expectPending(surface = "lockscreen")
                expectPending(surface = "web")
                expectPending(foregroundHeader = false)
                expectPending(biometricHeader = false)
                expectPending(foregroundBody = false)
                expectPending(biometricBody = false)
            }

            // Deny still succeeds on cloud L3
            val v2CloudDeny = client.post("/v2/approvals/$cloudUnifiedId/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "deny")))
            }
            assertEquals(HttpStatusCode.OK, v2CloudDeny.status)
            assertEquals("denied", json.decodeFromString<ApprovalResolveResponse>(v2CloudDeny.bodyAsText()).status)
            assertEquals(listOf(Triple("amber:run-cloud-l3", "tc-cloud-l3", false)), decided)

            // 2) Mac-reported L3 approval: notification approval blocked (403); Mac local sync (200) still works.
            assertEquals(
                HttpStatusCode.Created,
                client.post("/v2/devices/self/approvals") {
                    header(HttpHeaders.Authorization, "Bearer $macToken")
                    contentType(ContentType.Application.Json)
                    setBody(
                        json.encodeToString(
                            DeviceApprovalReportRequest(
                                id = "mac-l3-h02",
                                toolCallId = "tc-mac-l3",
                                toolName = "terminal_exec",
                                detail = "rm -rf /tmp/h02",
                                riskLevel = "L3",
                                highRisk = true,
                                requiresLocalApproval = true,
                            ),
                        ),
                    )
                }.status,
            )
            val remoteMacL3 = client.post("/v2/approvals/mac-l3-h02/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                header("X-Amber-Surface", "notification")
                header("X-Amber-Trusted-Foreground", "true")
                header("X-Amber-Biometric-Verified", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve", trustedForeground = true, biometricVerified = true)))
            }
            assertEquals(HttpStatusCode.Forbidden, remoteMacL3.status)
            val remoteMacErr = json.parseToJsonElement(remoteMacL3.bodyAsText()).jsonObject
            assertEquals("remote_l3_approval_suspended", remoteMacErr["code"]?.jsonPrimitive?.content)
            assertEquals(true, remoteMacErr["requiresLocalApproval"]?.jsonPrimitive?.booleanOrNull)

            val macLocalConfirm = client.post("/v2/approvals/mac-l3-h02/resolve") {
                header(HttpHeaders.Authorization, "Bearer $macToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, macLocalConfirm.status)
            assertEquals("approved", json.decodeFromString<ApprovalResolveResponse>(macLocalConfirm.bodyAsText()).status)

            // 3) Screen recording L3 approval: lockscreen approval blocked (403), deny still works (200).
            assertTrue(
                state.deviceToolMailbox.updateCapabilities(
                    macDev,
                    DeviceCapabilitiesRequest(
                        platform = "macos",
                        protocol = "device-tool/1",
                        appVersion = "2.6.8",
                        tools = listOf("screen.record"),
                        consent = mapOf("screen.record" to true),
                    ),
                ).isSuccess,
            )
            state.deviceToolMailbox.pollCalls(macDev, waitSeconds = 0)
            val recCall = state.deviceToolMailbox.invokeFromClient(
                requester = iosDev,
                targetDeviceId = macId,
                tool = "screen.record",
                arguments = buildJsonObject { put("seconds", 5) },
                waitSeconds = 0,
                conversationId = null,
                pairedDevices = state.loadDevicesStrict(),
            )
            assertEquals("pending", recCall.status)
            val recApprovalId = "screen_record:${recCall.callId}"

            val recApprove = client.post("/v2/approvals/$recApprovalId/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                header("X-Amber-Surface", "lockscreen")
                header("X-Amber-Trusted-Foreground", "true")
                header("X-Amber-Biometric-Verified", "true")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve", trustedForeground = true, biometricVerified = true)))
            }
            assertEquals(HttpStatusCode.Forbidden, recApprove.status)
            val recErr = json.parseToJsonElement(recApprove.bodyAsText()).jsonObject
            assertEquals("remote_l3_approval_suspended", recErr["code"]?.jsonPrimitive?.content)
            assertEquals(true, recErr["requiresLocalApproval"]?.jsonPrimitive?.booleanOrNull)

            val recDeny = client.post("/v2/approvals/$recApprovalId/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "deny")))
            }
            assertEquals(HttpStatusCode.OK, recDeny.status)
            assertEquals("denied", json.decodeFromString<ApprovalResolveResponse>(recDeny.bodyAsText()).status)
            val recordingReplay = client.post("/v2/approvals/$recApprovalId/resolve") {
                header(HttpHeaders.Authorization, "Bearer $iosToken")
                contentType(ContentType.Application.Json)
                setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
            }
            assertEquals(HttpStatusCode.OK, recordingReplay.status)
            assertEquals("already_resolved", json.decodeFromString<ApprovalResolveResponse>(recordingReplay.bodyAsText()).status)
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun h02OrdinaryApprovalsPreserveNativePlatformAndLegacySurfaceContracts() = testApplication {
        val dir = tempDir("h02-ordinary-native")
        val state = CloudGatewayState(dir)
        try {
            application { configureCloudGateway(state) }
            state.registerDecisionListener { _, _, _ -> true }
            for ((platform, level) in listOf("android" to "L1", "harmony" to "L2")) {
                val (_, token) = pairDevice(state, platform, platform)
                for (legacy in listOf(true, false)) {
                    val callId = "call-$platform-$legacy"
                    val key = "amber:run-$callId"
                    state.upsertSession(
                        SessionDto(
                            key = key,
                            subject = "普通操作",
                            state = "waiting",
                            updatedAt = 1.0,
                            pendingApproval = PendingApprovalDto(
                                toolCallId = callId,
                                tool = "workspace_file_read",
                                detail = "",
                                highRisk = false,
                                riskLevel = level,
                            ),
                        ),
                    )
                    if (legacy) {
                        val body = """{"sessionKey":"$key","toolCallId":"$callId","allow":true}"""
                        val background = client.post("/v1/amber/decision") {
                            header(HttpHeaders.Authorization, "Bearer $token")
                            contentType(ContentType.Application.Json)
                            setBody(body)
                        }
                        assertEquals(HttpStatusCode.Forbidden, background.status)
                        val foreground = client.post("/v1/amber/decision") {
                            header(HttpHeaders.Authorization, "Bearer $token")
                            header("X-Amber-Trusted-Foreground", "true")
                            header("X-Amber-Biometric-Verified", "true")
                            contentType(ContentType.Application.Json)
                            setBody(body)
                        }
                        assertEquals(HttpStatusCode.OK, foreground.status)
                    } else {
                        val response = client.post("/v2/approvals/$callId/resolve") {
                            header(HttpHeaders.Authorization, "Bearer $token")
                            contentType(ContentType.Application.Json)
                            setBody(json.encodeToString(ApprovalResolveRequest(decision = "approve")))
                        }
                        assertEquals(HttpStatusCode.OK, response.status)
                    }
                }
            }
        } finally {
            state.close()
            dir.deleteRecursively()
        }
    }
}
