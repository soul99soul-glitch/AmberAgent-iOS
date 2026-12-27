package app.amber.cloud.gateway

import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID

import app.amber.cloud.config.CloudConfigurationManager
import app.amber.cloud.config.ConfigurationApiException
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueReplyRefInput
import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.isVisibleTo
import app.amber.cloud.orchestration.MailWatchFilter
import app.amber.cloud.orchestration.MailWatchRecord
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.OpenLoopStore
import app.amber.cloud.proactive.CreatedProactiveWebhook
import app.amber.cloud.proactive.FollowupBatchUploadRequest
import app.amber.cloud.proactive.L1DeterministicFilter
import app.amber.cloud.proactive.ProactiveFeedbackAction
import app.amber.cloud.proactive.ProactiveFollowupCandidate
import app.amber.cloud.proactive.ProactiveFollowupStore
import app.amber.cloud.proactive.ProactiveMonitorRecord
import app.amber.cloud.proactive.ProactiveRunHistoryEntry
import app.amber.cloud.proactive.ProactiveRunResult
import app.amber.cloud.proactive.ProactiveTriggerSignal
import app.amber.cloud.proactive.ProactiveWakeupRecord
import app.amber.cloud.proactive.ProactiveWebhookRecord
import app.amber.cloud.proactive.RestraintStatusSnapshot
import app.amber.cloud.proactive.RestraintVerdict
import app.amber.cloud.proactive.SilentDiscoveryNote
import app.amber.cloud.proactive.readBoundedBody
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudDataManageTool
import app.amber.cloud.security.CredentialRedactor
import app.amber.core.model.ConversationMemoryMode
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.request.receiveChannel
import io.ktor.server.request.receiveText
import io.ktor.server.response.header
import io.ktor.server.response.respondText
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.patch
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.time.format.DateTimeParseException
import java.util.UUID

@Serializable
private data class CreateMailWatchRequest(
    val conversationId: String,
    val originLedgerId: String = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
    val anchorEventId: String,
    val pairedDeviceId: String,
    val accountBinding: String,
    val filter: MailWatchFilter,
    val durationHours: Int = OpenLoopStore.DEFAULT_MAIL_WATCH_HOURS,
)

@Serializable
data class MailWatchSummaryDto(
    val id: String,
    val conversationId: String,
    val pairedDeviceId: String,
    val accountBinding: String,
    val status: String,
    val lastFullCheckAtMs: Long? = null,
    val lastCheckStatus: String = "pending",
    val gapDetected: Boolean = false,
    val gapFromMs: Long? = null,
    val gapToMs: Long? = null,
    val expiresAtMs: Long,
    val filterSummary: String = "",
)

@Serializable
data class ProactiveSummaryResponseDto(
    val monitors: List<ProactiveMonitorRecord>,
    val webhooks: List<ProactiveWebhookRecord>,
    val restraint: RestraintStatusSnapshot,
    val recentRuns: List<ProactiveRunHistoryEntry>,
    val wakeups: List<ProactiveWakeupRecord> = emptyList(),
    val openLoopsCount: Int = 0,
    val mailWatches: List<MailWatchSummaryDto> = emptyList(),
    val silentNotes: List<SilentDiscoveryNote> = emptyList(),
    val activeStorylinesCount: Int = 0,
    val storylines: List<StorylineDto> = emptyList(),
)

private fun MailWatchRecord.toSummaryDto(): MailWatchSummaryDto = MailWatchSummaryDto(
    id = id,
    conversationId = conversationId,
    pairedDeviceId = pairedDeviceId,
    accountBinding = accountBinding,
    status = status,
    lastFullCheckAtMs = lastFullCheckAtMs,
    lastCheckStatus = lastCheckStatus,
    gapDetected = gapDetected,
    gapFromMs = gapFromMs,
    gapToMs = gapToMs,
    expiresAtMs = expiresAtMs,
    filterSummary = filter.summary,
)

private const val MAX_WEBHOOK_BODY_BYTES = 64 * 1024
private val PROACTIVE_SIGNAL_ID_REGEX = Regex("^[A-Za-z0-9_-]{1,48}$")
private val JSON_INTEGER = Regex("""-?(0|[1-9][0-9]*)""")

/**
 * 主动自动化 v2 REST API 与个人签名入站 Webhook 端点：
 * - `POST /v2/triggers/webhook/{id}`（独立 HMAC-SHA256 / Bearer 恒定时间验签，无需配对设备 token）
 * - `GET  /v2/proactive/summary`
 * - `GET/POST /v2/proactive/storylines`, `DELETE /v2/proactive/storylines/{id}`, `POST /v2/proactive/storylines/{id}/mute`
 * - `POST /v2/proactive/monitors`, `PATCH /v2/proactive/monitors/{id}`, `DELETE /v2/proactive/monitors/{id}`
 * - `POST /v2/proactive/webhooks`, `PATCH /v2/proactive/webhooks/{id}`, `DELETE /v2/proactive/webhooks/{id}`
 * - `PATCH /v2/proactive/restraint`
 */
internal fun Application.configureProactiveRoutes(
    state: CloudGatewayState,
    kernel: CloudAgentKernel,
) {
    val json = gatewayJson
    suspend fun ApplicationCall.respondJson(status: Int, payload: String) =
        respondGatewayJson(payload, HttpStatusCode.fromValue(status))

    fun ApplicationCall.canReadSignal(event: DialogueEvent?, deviceId: String): Boolean =
        event != null && event.isVisibleTo(deviceId) &&
            (!event.privateAudienceOnly || request.queryParameters["conversationId"] == (event.conversationId ?: PRIMARY_CONVERSATION_ID.toString()))

    suspend fun ApplicationCall.respondError(status: Int, message: String) =
        respondGatewayError(status, message, redact = true)

    suspend fun ApplicationCall.parseJsonBody(): JsonObject? {
        val raw = try {
            receiveText()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return null
        }
        if (raw.isBlank()) return JsonObject(emptyMap())
        return runCatching { json.parseToJsonElement(raw).jsonObject }.getOrNull()
    }

    suspend fun ApplicationCall.authenticateOwnerDevice(requireManagement: Boolean = false): PairedDevice? =
        authenticateGatewayDevice(state, requireManagement = requireManagement, corruptedMessage = "device_registry_unavailable", redactError = true)

    fun visibleSilentPool(activeLoops: List<OpenLoopRecord>) = kernel.publicSilentPool(activeLoops)

    fun publicNotes(activeLoops: List<OpenLoopRecord>): List<SilentDiscoveryNote> {
        val pool = visibleSilentPool(activeLoops)
        val dismissed = kernel.orchestrationStore.dialogue.dismissedSignalsIn(pool.map { it.signalId })
        val views = kernel.orchestrationStore.dialogue.noteViews()
        return pool.filterNot { it.signalId in dismissed }.take(20).map { note ->
            val view = views[note.signalId] ?: return@map note
            note.copy(title = view.title ?: note.title, summary = view.body ?: note.summary)
        }
    }

    suspend fun ApplicationCall.stopStoryline(mute: Boolean) {
        val device = authenticateOwnerDevice(requireManagement = true) ?: return
        val id = parameters["id"].orEmpty()
        val store = kernel.orchestrationStore.openLoops
        val loop = store.getLoop(id)
        val target = if (mute) OpenLoopRecord.STATUS_MUTED else OpenLoopRecord.STATUS_REVOKED
        if (loop == null || loop.details.story == null || !loop.isPublicMainLoop() || loop.ownerId != device.id ||
            !store.closeLoop(id, target, kernel.clockMs())
        ) return respondError(404, "storyline_not_found")
        state.recordAudit("proactive-storyline-$target", mapOf("device" to device.id, "loopId" to id))
        respondGatewayJson(JsonObject.serializer(), buildJsonObject {
            put("id", id)
            put(if (mute) "muted" else "deleted", true)
        })
    }

    routing {
        // -----------------------------------------------------------------
        // 1. 个人签名入站 Webhook（独立验签，不要求配对设备 token）
        // -----------------------------------------------------------------
        post("/v2/triggers/webhook/{id}") {
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val webhook = kernel.proactiveWebhookStore.get(id)
            if (webhook == null) {
                call.respondError(404, "webhook_not_found")
                return@post
            }
            if (!webhook.enabled) {
                call.respondError(403, "webhook_disabled")
                return@post
            }

            if ((call.request.header(HttpHeaders.ContentLength)?.toLongOrNull() ?: 0L) > MAX_WEBHOOK_BODY_BYTES) {
                call.respondError(413, "webhook_payload_too_large")
                return@post
            }
            val rawBytes = try {
                call.receiveChannel().readBoundedBody(MAX_WEBHOOK_BODY_BYTES)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                call.respondError(400, "invalid_request_body")
                return@post
            }
            if (rawBytes == null) {
                call.respondError(413, "webhook_payload_too_large")
                return@post
            }

            val signatureHeader = call.request.header("X-Amber-Signature")
            val authHeader = call.request.header(HttpHeaders.Authorization)
            val verified = kernel.proactiveWebhookStore.verifyInboundAuth(
                webhookId = id,
                rawBodyBytes = rawBytes,
                signatureHeader = signatureHeader,
                authorizationHeader = authHeader,
            )
            if (!verified) {
                state.recordAudit("proactive-webhook-unauthorized", mapOf("webhookId" to id))
                call.respondError(401, "invalid_webhook_signature")
                return@post
            }

            val rawText = String(rawBytes, StandardCharsets.UTF_8)
            val payloadHash = L1DeterministicFilter.sha256Hex(rawBytes)
            val deliveryId = call.request.header("X-Amber-Delivery")?.trim()?.takeIf { it.isNotEmpty() }?.let { id ->
                if (id.length <= 128 && CredentialRedactor.redact(id) == id) id else L1DeterministicFilter.sha256Hex(id)
            } ?: payloadHash
            val redactedPayload = CredentialRedactor.redact(rawText)
            val nowMs = System.currentTimeMillis()
            val signal = ProactiveTriggerSignal.WebhookInboundSignal(
                signalId = "whsig_" + UUID.randomUUID().toString().replace("-", "").take(12),
                webhookId = webhook.id,
                webhookName = webhook.name,
                deliveryId = deliveryId,
                signedPayloadHash = payloadHash.takeIf { signatureHeader != null },
                instruction = webhook.instruction,
                redactedPayload = redactedPayload,
                timestampEpochMs = nowMs,
            )

            val runResult = kernel.triggerProactiveSignal(signal, nowOverrideMs = nowMs)
            val (outcome, detail) = when (runResult) {
                is ProactiveRunResult.DroppedAtL1 -> "duplicate" to runResult.outcome.reason
                is ProactiveRunResult.PushedAtL3 -> {
                    if (runResult.durablyRecorded == false) {
                        return@post call.respondError(503, "delivery_write_failed")
                    }
                    kernel.proactiveWebhookStore.recordTriggered(webhook.id, nowMs)
                    "pushed" to (runResult.l2Score?.summary ?: runResult.card.title)
                }
                is ProactiveRunResult.SuppressedAtGate -> {
                    kernel.proactiveWebhookStore.recordTriggered(webhook.id, nowMs)
                    val reason = when (val v = runResult.restraintVerdict) {
                        is RestraintVerdict.SuppressedQuietHours -> v.reason
                        is RestraintVerdict.DeferredByBudget -> v.reason
                        is RestraintVerdict.DroppedLowScore -> v.reason
                        is RestraintVerdict.AllowedToPush -> "allowed"
                    }
                    "suppressed" to reason
                }
            }

            state.recordAudit(
                "proactive-webhook-inbound",
                mapOf("webhookId" to webhook.id, "deliveryId" to deliveryId, "outcome" to outcome),
            )
            val receipt = buildJsonObject {
                put("ok", true)
                put("webhookId", webhook.id)
                put("deliveryId", deliveryId)
                put("signalId", signal.signalId)
                put("outcome", outcome)
                put("detail", CredentialRedactor.redact(detail).take(240))
            }
            call.respondJson(200, json.encodeToString(JsonObject.serializer(), receipt))
        }

        // -----------------------------------------------------------------
        // 2. 主人统一管理端点（复用已配对设备鉴权）
        // -----------------------------------------------------------------
        get("/v2/proactive/summary") {
            val device = call.authenticateOwnerDevice() ?: return@get
            val nowMs = kernel.clockMs()
            val activeLoops = kernel.orchestrationStore.openLoops.listLoops(
                statuses = OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES,
            )
            val currentLoops = activeLoops.filter { it.expiresAtMs > nowMs }
            val storylines = currentLoops.mapNotNull { it.storyline(device.id, compact = true) }
            val watches = kernel.orchestrationStore.openLoops.listMailWatches(includeInactive = false)
                .filter { it.ownerId == device.id }
                .map { it.toSummaryDto() }
            val dto = ProactiveSummaryResponseDto(
                monitors = kernel.proactiveMonitorStore.list(includeDisabled = true),
                webhooks = kernel.proactiveWebhookStore.list(),
                restraint = kernel.proactiveEngine.restraintGate.statusSnapshot(nowMs),
                recentRuns = kernel.proactiveRunHistoryStore.recent(20),
                wakeups = kernel.proactiveWakeupStore.listForOwner(),
                openLoopsCount = activeLoops.count { it.kind != OpenLoopRecord.KIND_MAIL_WATCH || it.ownerId == device.id },
                mailWatches = watches,
                silentNotes = publicNotes(currentLoops),
                activeStorylinesCount = storylines.size,
                storylines = storylines,
            )
            call.respondJson(200, json.encodeToString(ProactiveSummaryResponseDto.serializer(), dto))
        }

        // Confirm a finite set before the user chooses Clear. The existing per-ID feedback
        // route then checks ownership again and acknowledges each archived note independently.
        get("/v2/proactive/notes/snapshot") {
            val device = call.authenticateOwnerDevice() ?: return@get
            val now = kernel.clockMs()
            val active = kernel.orchestrationStore.openLoops.listLoops(OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES)
                .filter { it.expiresAtMs > now }
            val dialogue = kernel.orchestrationStore.dialogue
            val silent = visibleSilentPool(active).map { it.signalId }
            val (through, delivered) = dialogue.noteSnapshot(device.id)
            val ids = (delivered + (silent - dialogue.dismissedSignalsIn(silent))).distinct()
                .filter { PROACTIVE_SIGNAL_ID_REGEX.matches(it) }
            call.respondGatewayJson(JsonObject.serializer(), buildJsonObject {
                put("throughSeq", through)
                put("signalIds", JsonArray(ids.map { JsonPrimitive(it) }))
            })
        }

        get("/v2/proactive/storylines") {
            val device = call.authenticateOwnerDevice() ?: return@get
            val nowMs = kernel.clockMs()
            val store = kernel.orchestrationStore.openLoops
            val active = store.listLoops(OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES).filter { it.expiresAtMs > nowMs }
            val facts = store.listDeliveredFacts(nowMs).mapNotNull { it.deliveredFact(store.getLoop(it.loopId)) }
            call.respondGatewayJson(StorylineSyncDto.serializer(), StorylineSyncDto(
                storylines = active.mapNotNull { it.storyline(device.id) },
                deliveredFacts = facts,
                silentNotes = publicNotes(active),
            ))
        }

        post("/v2/proactive/storylines") {
            val device = call.authenticateOwnerDevice(requireManagement = true) ?: return@post
            val raw = call.readBoundedGatewayUtf8(16 * 1024, "invalid_storyline", "storyline_too_large") ?: return@post
            val memory = kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode
            if (memory != null && memory != ConversationMemoryMode.ENABLED) return@post call.respondError(403, "memory_disabled")
            val loop = try {
                val body = json.parseToJsonElement(raw) as? JsonObject ?: return@post call.respondError(400, "invalid_storyline")
                val localDevice = body["localDeviceId"] as? JsonPrimitive
                if (localDevice?.isString != true) return@post call.respondError(400, "invalid_storyline")
                if (localDevice.content != device.id) return@post call.respondError(403, "device_mismatch")
                kernel.orchestrationStore.openLoops.uploadStory(body, device.id, kernel.clockMs())
            } catch (_: IllegalArgumentException) {
                return@post call.respondError(400, "invalid_storyline")
            } ?: return@post call.respondError(409, "storyline_unavailable")
            state.recordAudit("proactive-storyline-upsert", mapOf("device" to device.id, "loopId" to loop.id))
            call.respondGatewayJson(JsonObject.serializer(), buildJsonObject {
                put("storyline", json.encodeToJsonElement(StorylineDto.serializer(), checkNotNull(loop.storyline(device.id))))
            })
        }

        patch("/v2/proactive/storylines/{id}") {
            val device = call.authenticateOwnerDevice(requireManagement = true) ?: return@patch
            val id = call.parameters["id"].orEmpty()
            val raw = call.readBoundedGatewayUtf8(4096, "invalid_storyline", "storyline_too_large") ?: return@patch
            val result = try {
                val body = json.parseToJsonElement(raw) as? JsonObject ?: return@patch call.respondError(400, "invalid_storyline")
                CloudDataManageTool.editStoryline(kernel, device, id, body)
            } catch (_: IllegalArgumentException) {
                return@patch call.respondError(400, "invalid_storyline")
            }
            if (result["ok"] != JsonPrimitive(true)) {
                val error = result["error"]?.jsonPrimitive?.content ?: "invalid_storyline"
                val status = when (error) {
                    "not_found" -> 404
                    "memory_disabled" -> 403
                    "storyline_unavailable" -> 409
                    else -> 400
                }
                return@patch call.respondError(status, error)
            }
            state.recordAudit("proactive-storyline-edit", mapOf("device" to device.id, "loopId" to id))
            call.respondGatewayJson(JsonObject.serializer(), result)
        }

        delete("/v2/proactive/storylines/{id}") { call.stopStoryline(mute = false) }
        post("/v2/proactive/storylines/{id}/mute") { call.stopStoryline(mute = true) }

        get("/v2/proactive/mail-watches") {
            val device = call.authenticateOwnerDevice() ?: return@get
            val watches = kernel.orchestrationStore.openLoops.listMailWatches(includeInactive = true)
                .filter { it.ownerId == device.id }
                .map { it.toSummaryDto() }
            val resp = buildJsonObject {
                put("mailWatches", json.encodeToJsonElement(kotlinx.serialization.builtins.ListSerializer(MailWatchSummaryDto.serializer()), watches))
            }
            call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
        }

        post("/v2/proactive/mail-watches") {
            val device = call.authenticateOwnerDevice(requireManagement = true) ?: return@post
            val body = call.parseJsonBody() ?: return@post call.respondError(400, "invalid_json")
            try {
                val request = json.decodeFromJsonElement(CreateMailWatchRequest.serializer(), body)
                require("initialHistoryId" !in body) { "history_baseline_is_device_owned" }
                val targetMac = state.findDeviceById(request.pairedDeviceId)
                val caps = state.deviceToolMailbox.capabilitiesOf(request.pairedDeviceId)
                val binding = request.accountBinding.trim().lowercase()
                if (targetMac?.platform != "macos" || caps == null || binding.isEmpty() ||
                    !binding.equals(caps.accountBinding, ignoreCase = true) ||
                    caps.mailModelDestination == null || caps.mailModelDestination != kernel.modelClient.mailDestination ||
                    caps.consent["mailWatch"] != true || "local_mail_delta" !in caps.tools
                ) return@post call.respondError(403, "mail_watch_not_authorized")

                val anchor = kernel.orchestrationStore.dialogue.resolveAuthorizedReplyTo(
                    DialogueReplyRefInput(request.conversationId, request.originLedgerId, request.anchorEventId),
                    expectedConversationId = request.conversationId,
                    viewerDeviceId = device.id,
                )
                if (anchor?.role != "user") return@post call.respondError(404, "anchor_not_found")
                val (watch, _) = kernel.orchestrationStore.openLoops.createMailWatch(
                    ownerId = device.id,
                    conversationId = anchor.conversationId,
                    originLedgerId = anchor.originLedgerId,
                    anchorEventId = anchor.eventId,
                    anchorPreview = anchor.preview,
                    pairedDeviceId = targetMac.id,
                    accountBinding = binding,
                    filter = request.filter,
                    initialHistoryId = null,
                    durationHours = request.durationHours,
                    nowMs = kernel.clockMs(),
                )
                state.recordAudit("proactive-mail-watch-create", mapOf("device" to device.id, "watchId" to watch.id))
                val resp = buildJsonObject {
                    put("mailWatch", json.encodeToJsonElement(MailWatchSummaryDto.serializer(), watch.toSummaryDto()))
                }
                call.respondJson(201, json.encodeToString(JsonObject.serializer(), resp))
            } catch (e: IllegalStateException) {
                call.respondError(409, e.message ?: "open_loop_limit_reached")
            } catch (e: IllegalArgumentException) {
                call.respondError(400, e.message ?: "invalid_mail_watch")
            }
        }

        delete("/v2/proactive/mail-watches/{id}") {
            val device = call.authenticateOwnerDevice() ?: return@delete
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val loops = kernel.orchestrationStore.openLoops
            val revoked = loops.getMailWatch(id)?.ownerId == device.id &&
                loops.revokeMailWatch(id, "user_revoked", kernel.clockMs())
            if (!revoked) {
                call.respondError(404, "mail_watch_not_found")
            } else {
                state.recordAudit("proactive-mail-watch-revoke", mapOf("device" to device.id, "watchId" to id))
                val resp = buildJsonObject {
                    put("revoked", true)
                    put("id", id)
                }
                call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
            }
        }

        delete("/v2/proactive/open-loops/{id}") {
            val device = call.authenticateOwnerDevice() ?: return@delete
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val loop = kernel.orchestrationStore.openLoops.getLoop(id)
            val closed = loop?.ownerId == device.id && loop.status != OpenLoopRecord.STATUS_REVOKED &&
                kernel.orchestrationStore.openLoops.closeLoop(id, OpenLoopRecord.STATUS_MUTED, kernel.clockMs())
            if (!closed) {
                call.respondError(404, "open_loop_not_found")
            } else {
                state.recordAudit("proactive-open-loop-mute", mapOf("device" to device.id, "loopId" to id))
                val resp = buildJsonObject {
                    put("muted", true)
                    put("id", id)
                }
                call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
            }
        }

        delete("/v2/proactive/wakeups/{id}") {
            val device = call.authenticateOwnerDevice() ?: return@delete
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val cancelled = if (id.isNotEmpty()) kernel.proactiveWakeupStore.cancel(id) else false
            if (!cancelled) {
                call.respondError(404, "wakeup_not_found")
            } else {
                state.recordAudit("proactive-wakeup-cancel", mapOf("device" to device.id, "wakeupId" to id))
                val resp = buildJsonObject {
                    put("cancelled", true)
                    put("id", id)
                }
                call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
            }
        }

        get("/v2/proactive/followups") {
            call.authenticateOwnerDevice() ?: return@get
            val active = kernel.proactiveFollowupStore.listActive(kernel.clockMs())
            val resp = buildJsonObject {
                put(
                    "candidates",
                    json.encodeToJsonElement(
                        kotlinx.serialization.builtins.ListSerializer(ProactiveFollowupCandidate.serializer()),
                        active,
                    ),
                )
            }
            call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
        }

        post("/v2/proactive/followups") {
            val device = call.authenticateOwnerDevice() ?: return@post
            if ((call.request.header(HttpHeaders.ContentLength)?.toLongOrNull() ?: 0L) > ProactiveFollowupStore.MAX_BATCH_BYTES) {
                call.respondError(413, "followup_payload_too_large")
                return@post
            }
            val rawBytes = try {
                call.receiveChannel().readBoundedBody(ProactiveFollowupStore.MAX_BATCH_BYTES)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                call.respondError(400, "invalid_request_body")
                return@post
            }
            if (rawBytes == null) {
                call.respondError(413, "followup_payload_too_large")
                return@post
            }
            val req = runCatching {
                json.decodeFromString(FollowupBatchUploadRequest.serializer(), String(rawBytes, StandardCharsets.UTF_8))
            }.getOrElse {
                call.respondError(400, "invalid_followup_payload")
                return@post
            }
            val combined = if (req.candidates.isNotEmpty()) req.candidates else req.items
            when (val outcome = kernel.proactiveFollowupStore.upsertBatch(device.id, combined, kernel.clockMs())) {
                is ProactiveFollowupStore.UpsertResult.Invalid -> {
                    call.respondError(outcome.status, outcome.error)
                }
                is ProactiveFollowupStore.UpsertResult.Accepted -> {
                    state.recordAudit(
                        "proactive-followups-upsert",
                        mapOf(
                            "device" to device.id,
                            "accepted" to outcome.acceptedCount.toString(),
                            "stored" to outcome.storedCount.toString(),
                        ),
                    )
                    val resp = buildJsonObject {
                        put("ok", true)
                        put("accepted", outcome.acceptedCount)
                        put("storedCount", outcome.storedCount)
                    }
                    call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
                }
            }
        }

        get("/v2/proactive/signals/{signalId}") {
            val device = call.authenticateOwnerDevice() ?: return@get
            val signalId = call.parameters["signalId"].orEmpty()
            if (!PROACTIVE_SIGNAL_ID_REGEX.matches(signalId)) {
                call.respondError(400, "invalid_signal_id")
                return@get
            }
            val event = kernel.orchestrationStore.dialogue.findEvent("proactive:$signalId")
            if (event == null || !call.canReadSignal(event, device.id)) {
                call.respondError(404, "signal_not_found")
                return@get
            }
            val resp = buildJsonObject {
                put("event", json.encodeToJsonElement(DialogueEvent.serializer(), event))
            }
            call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
        }

        post("/v2/proactive/signals/{signalId}/feedback") {
            val device = call.authenticateOwnerDevice() ?: return@post
            val signalId = call.parameters["signalId"].orEmpty()
            if (!PROACTIVE_SIGNAL_ID_REGEX.matches(signalId)) {
                call.respondError(400, "invalid_signal_id")
                return@post
            }
            val event = kernel.orchestrationStore.dialogue.findEvent("proactive:$signalId")
            if (event != null && !call.canReadSignal(event, device.id)) return@post call.respondError(404, "signal_not_found")
            val body = call.parseJsonBody() ?: return@post call.respondError(400, "invalid_json")
            val rawAction = (body["action"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty()
            // An archive removes one note. Unlike explicit negative feedback it never mutes the topic.
            if (rawAction == "archive" || event == null) {
                val now = kernel.clockMs()
                if (event == null) {
                    if (rawAction !in setOf("archive", ProactiveFeedbackAction.DISMISS.wire) ||
                        kernel.publicSilentPool().none { it.signalId == signalId }) {
                        return@post call.respondError(404, "signal_not_found")
                    }
                }
                val dialogue = kernel.orchestrationStore.dialogue
                val applied = dialogue.dismissedSignalsIn(listOf(signalId)).isEmpty()
                if (applied) {
                    dialogue.recordProactiveDismissal(signalId, ProactiveFeedbackAction.DISMISS.wire, now)
                    state.publishSyncHint("proactive", now)
                }
                return@post call.respondGatewayJson(JsonObject.serializer(), buildJsonObject {
                    put("ok", true)
                    put("action", rawAction)
                    put("applied", applied)
                })
            }
            val action = ProactiveFeedbackAction.entries.firstOrNull { it.wire == rawAction }
            if (action == null) {
                call.respondError(400, "invalid_action")
                return@post
            }
            val topic = event.proactive?.topicKey
            if (action == ProactiveFeedbackAction.MUTE_TOPIC && topic?.startsWith("openloop:") == true) {
                val loops = kernel.orchestrationStore.openLoops.listLoops(OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES)
                if (loops.any { it.details.topicKey == topic && it.details.story != null && it.ownerId != device.id }) {
                    return@post call.respondError(404, "signal_not_found")
                }
            }
            val snoozeMinutes = (body["snoozeMinutes"]?.jsonPrimitive?.intOrNull
                ?: body["snooze_minutes"]?.jsonPrimitive?.intOrNull
                ?: 60).coerceIn(15, 1440)
            val muteHours = (body["muteHours"]?.jsonPrimitive?.intOrNull
                ?: body["mute_hours"]?.jsonPrimitive?.intOrNull
                ?: 168).coerceIn(1, 720)

            val result = try {
                kernel.applyProactiveFeedback(
                    signalId = signalId,
                    action = action,
                    snoozeMinutes = snoozeMinutes,
                    muteHours = muteHours,
                )
            } catch (e: IllegalArgumentException) {
                return@post call.respondError(409, e.message ?: "feedback_unavailable")
            }
            when (result) {
                CloudAgentKernel.ProactiveFeedbackResult.SignalNotFound -> {
                    call.respondError(404, "signal_not_found")
                }
                is CloudAgentKernel.ProactiveFeedbackResult.Applied -> {
                    if (result.applied && action in setOf(ProactiveFeedbackAction.DISMISS, ProactiveFeedbackAction.MUTE_TOPIC)) {
                        state.publishSyncHint("proactive", kernel.clockMs())
                    }
                    state.recordAudit(
                        "proactive-signal-feedback",
                        mapOf(
                            "device" to device.id,
                            "signalId" to signalId,
                            "action" to action.wire,
                            "applied" to result.applied.toString(),
                        ),
                    )
                    val resp = buildJsonObject {
                        put("ok", true)
                        put("action", action.wire)
                        put("applied", result.applied)
                        result.wakeupId?.let { put("wakeupId", it) }
                        result.mutedUntilEpochMs?.let { put("mutedUntilEpochMs", it) }
                    }
                    call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
                }
            }
        }

        post("/v2/proactive/restraint/unmute") {
            val device = call.authenticateOwnerDevice() ?: return@post
            val body = call.parseJsonBody() ?: return@post call.respondError(400, "invalid_json")
            val topicKey = (body["topicKey"]?.jsonPrimitive?.contentOrNull
                ?: body["topic_key"]?.jsonPrimitive?.contentOrNull)
                ?.trim()
                .orEmpty()
            if (topicKey.isEmpty()) {
                call.respondError(400, "missing_topic_key")
                return@post
            }
            val snapshot = kernel.proactiveEngine.restraintGate.unmuteTopic(topicKey)
            state.recordAudit(
                "proactive-restraint-unmute",
                mapOf("device" to device.id, "topicKey" to topicKey.take(160)),
            )
            val resp = buildJsonObject {
                put("restraint", json.encodeToJsonElement(RestraintStatusSnapshot.serializer(), snapshot))
            }
            call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
        }

        post("/v2/proactive/monitors") {
            val device = call.authenticateOwnerDevice() ?: return@post
            val body = call.parseJsonBody() ?: return@post call.respondError(400, "invalid_json")
            val url = body["url"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val title = body["title"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val conditionPrompt = body["conditionPrompt"]?.jsonPrimitive?.contentOrNull
                ?: body["condition_prompt"]?.jsonPrimitive?.contentOrNull
                ?: ""
            val intervalMinutes = body["intervalMinutes"]?.jsonPrimitive?.intOrNull
                ?: body["interval_minutes"]?.jsonPrimitive?.intOrNull
                ?: 15
            val enabled = body["enabled"]?.jsonPrimitive?.booleanOrNull ?: true
            try {
                val rawDeliveryModeEl = (body["deliveryMode"] ?: body["delivery_mode"])?.takeUnless { it is JsonNull }
                val deliveryMode = if (rawDeliveryModeEl != null) {
                    val prim = rawDeliveryModeEl as? JsonPrimitive
                        ?: throw IllegalArgumentException("deliveryMode 仅支持 immediate 或 digest")
                    if (!prim.isString) throw IllegalArgumentException("deliveryMode 仅支持 immediate 或 digest")
                    prim.content
                } else {
                    ProactiveMonitorRecord.DELIVERY_MODE_IMMEDIATE
                }
                val created = kernel.proactiveMonitorStore.create(
                    title = title,
                    url = url,
                    conditionPrompt = conditionPrompt,
                    intervalMinutes = intervalMinutes,
                    enabled = enabled,
                    deliveryMode = deliveryMode,
                )
                state.recordAudit("proactive-monitor-create", mapOf("device" to device.id, "monitorId" to created.id))
                val resp = buildJsonObject {
                    put("monitor", json.encodeToJsonElement(ProactiveMonitorRecord.serializer(), created))
                }
                call.respondJson(201, json.encodeToString(JsonObject.serializer(), resp))
            } catch (e: IllegalArgumentException) {
                call.respondError(400, e.message ?: "invalid_monitor")
            }
        }

        patch("/v2/proactive/monitors/{id}") {
            val device = call.authenticateOwnerDevice() ?: return@patch
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val body = call.parseJsonBody() ?: return@patch call.respondError(400, "invalid_json")
            try {
                val rawDeliveryModeEl = (body["deliveryMode"] ?: body["delivery_mode"])?.takeUnless { it is JsonNull }
                val deliveryMode = if (rawDeliveryModeEl != null) {
                    val prim = rawDeliveryModeEl as? JsonPrimitive
                        ?: throw IllegalArgumentException("deliveryMode 仅支持 immediate 或 digest")
                    if (!prim.isString) throw IllegalArgumentException("deliveryMode 仅支持 immediate 或 digest")
                    prim.content
                } else {
                    null
                }
                val updated = kernel.proactiveMonitorStore.update(
                    id = id,
                    title = body["title"]?.jsonPrimitive?.contentOrNull,
                    url = body["url"]?.jsonPrimitive?.contentOrNull,
                    conditionPrompt = body["conditionPrompt"]?.jsonPrimitive?.contentOrNull
                        ?: body["condition_prompt"]?.jsonPrimitive?.contentOrNull,
                    intervalMinutes = body["intervalMinutes"]?.jsonPrimitive?.intOrNull
                        ?: body["interval_minutes"]?.jsonPrimitive?.intOrNull,
                    enabled = body["enabled"]?.jsonPrimitive?.booleanOrNull,
                    deliveryMode = deliveryMode,
                )
                if (updated == null) {
                    call.respondError(404, "monitor_not_found")
                } else {
                    state.recordAudit("proactive-monitor-update", mapOf("device" to device.id, "monitorId" to updated.id))
                    val resp = buildJsonObject {
                        put("monitor", json.encodeToJsonElement(ProactiveMonitorRecord.serializer(), updated))
                    }
                    call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
                }
            } catch (e: IllegalArgumentException) {
                call.respondError(400, e.message ?: "invalid_monitor")
            }
        }

        delete("/v2/proactive/monitors/{id}") {
            val device = call.authenticateOwnerDevice() ?: return@delete
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val deleted = kernel.proactiveMonitorStore.delete(id)
            if (!deleted) {
                call.respondError(404, "monitor_not_found")
            } else {
                state.recordAudit("proactive-monitor-delete", mapOf("device" to device.id, "monitorId" to id))
                val resp = buildJsonObject {
                    put("deleted", true)
                    put("id", id)
                }
                call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
            }
        }

        post("/v2/proactive/webhooks") {
            val device = call.authenticateOwnerDevice() ?: return@post
            val body = call.parseJsonBody() ?: return@post call.respondError(400, "invalid_json")
            val name = body["name"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val instruction = body["instruction"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val enabled = body["enabled"]?.jsonPrimitive?.booleanOrNull ?: true
            try {
                val created = kernel.proactiveWebhookStore.create(
                    name = name,
                    instruction = instruction,
                    enabled = enabled,
                )
                state.recordAudit("proactive-webhook-create", mapOf("device" to device.id, "webhookId" to created.webhook.id))
                call.response.header(HttpHeaders.CacheControl, "no-store")
                call.respondJson(201, json.encodeToString(CreatedProactiveWebhook.serializer(), created))
            } catch (e: IllegalArgumentException) {
                call.respondError(400, e.message ?: "invalid_webhook")
            }
        }

        patch("/v2/proactive/webhooks/{id}") {
            val device = call.authenticateOwnerDevice() ?: return@patch
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val body = call.parseJsonBody() ?: return@patch call.respondError(400, "invalid_json")
            val updated = kernel.proactiveWebhookStore.update(
                id = id,
                name = body["name"]?.jsonPrimitive?.contentOrNull,
                enabled = body["enabled"]?.jsonPrimitive?.booleanOrNull,
                instruction = body["instruction"]?.jsonPrimitive?.contentOrNull,
            )
            if (updated == null) {
                call.respondError(404, "webhook_not_found")
            } else {
                state.recordAudit("proactive-webhook-update", mapOf("device" to device.id, "webhookId" to updated.id))
                val resp = buildJsonObject {
                    put("webhook", json.encodeToJsonElement(ProactiveWebhookRecord.serializer(), updated))
                }
                call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
            }
        }

        delete("/v2/proactive/webhooks/{id}") {
            val device = call.authenticateOwnerDevice() ?: return@delete
            val id = call.parameters["id"]?.let { URLDecoder.decode(it, StandardCharsets.UTF_8) }?.trim().orEmpty()
            val deleted = kernel.proactiveWebhookStore.delete(id)
            if (!deleted) {
                call.respondError(404, "webhook_not_found")
            } else {
                state.recordAudit("proactive-webhook-delete", mapOf("device" to device.id, "webhookId" to id))
                val resp = buildJsonObject {
                    put("deleted", true)
                    put("id", id)
                }
                call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
            }
        }

        patch("/v2/proactive/restraint") {
            val device = call.authenticateOwnerDevice(requireManagement = true) ?: return@patch
            val body = call.parseJsonBody() ?: return@patch call.respondError(400, "invalid_json")
            val remaining = body.toMutableMap()
            fun field(camel: String, snake: String): JsonPrimitive? {
                require(!(camel in remaining && snake in remaining)) { "$camel 不能重复指定" }
                val value = remaining.remove(camel) ?: remaining.remove(snake) ?: return null
                require(value is JsonPrimitive && value !is JsonNull) { "$camel 类型错误" }
                return value
            }
            fun integer(camel: String, snake: String): Int? = field(camel, snake)?.let {
                require(!it.isString && JSON_INTEGER.matches(it.content)) { "$camel 必须为整数" }
                it.content.toIntOrNull() ?: throw IllegalArgumentException("$camel 超出整数范围")
            }
            fun boolean(camel: String, snake: String): Boolean? = field(camel, snake)?.let {
                require(!it.isString) { "$camel 必须为布尔值" }
                it.booleanOrNull ?: throw IllegalArgumentException("$camel 必须为布尔值")
            }
            fun string(camel: String, snake: String): String? = field(camel, snake)?.let {
                require(it.isString) { "$camel 必须为字符串" }
                it.content
            }
            try {
                val pulseTime = string("pulseTime", "pulse_time")
                val quietHoursEnabled = boolean("quietHoursEnabled", "quiet_hours_enabled")
                val quietHoursStart = string("quietHoursStart", "quiet_hours_start")
                val quietHoursEnd = string("quietHoursEnd", "quiet_hours_end")
                val dailyMaxPushes = integer("dailyMaxPushes", "daily_max_pushes")
                val dailyMaxNotifications = integer("dailyMaxNotifications", "daily_max_notifications")
                val pulseEnabled = boolean("pulseEnabled", "pulse_enabled")
                val commitmentExtractionEnabled = boolean("commitmentExtractionEnabled", "commitment_extraction_enabled")
                val autoReactionsEnabled = boolean("autoReactionsEnabled", "auto_reactions_enabled")
                val heartbeatIntervalMinutes = integer("heartbeatIntervalMinutes", "heartbeat_interval_minutes")
                val heartbeatMaxDigsPerDay = integer("heartbeatMaxDigsPerDay", "heartbeat_max_digs_per_day")
                val heartbeatMaxTokensPerDay = integer("heartbeatMaxTokensPerDay", "heartbeat_max_tokens_per_day")
                val heartbeatMaxDeliveriesPerDay = integer("heartbeatMaxDeliveriesPerDay", "heartbeat_max_deliveries_per_day")
                val pushHidePreview = boolean("pushHidePreview", "push_hide_preview")
                require(remaining.isEmpty()) { "未知的 restraint 配置项" }

                val updated = kernel.proactiveEngine.restraintGate.updateConfig(
                    quietHoursEnabled = quietHoursEnabled,
                    quietHoursStart = quietHoursStart,
                    quietHoursEnd = quietHoursEnd,
                    dailyMaxPushes = dailyMaxPushes,
                    dailyMaxNotifications = dailyMaxNotifications,
                    pulseEnabled = pulseEnabled,
                    pulseTime = pulseTime,
                    commitmentExtractionEnabled = commitmentExtractionEnabled,
                    autoReactionsEnabled = autoReactionsEnabled,
                    heartbeatIntervalMinutes = heartbeatIntervalMinutes,
                    heartbeatMaxDigsPerDay = heartbeatMaxDigsPerDay,
                    heartbeatMaxTokensPerDay = heartbeatMaxTokensPerDay,
                    heartbeatMaxDeliveriesPerDay = heartbeatMaxDeliveriesPerDay,
                    pushHidePreview = pushHidePreview,
                    nowEpochMs = kernel.clockMs(),
                )
                state.recordAudit(
                    "proactive-restraint-update",
                    mapOf(
                        "device" to device.id,
                        "dailyMaxPushes" to updated.dailyMaxPushes.toString(),
                        "dailyMaxNotifications" to updated.dailyMaxNotifications.toString(),
                        "heartbeatIntervalMinutes" to updated.heartbeatIntervalMinutes.toString(),
                        "autoReactionsEnabled" to updated.autoReactionsEnabled.toString(),
                    ),
                )
                val resp = buildJsonObject {
                    put("restraint", json.encodeToJsonElement(RestraintStatusSnapshot.serializer(), updated))
                }
                call.respondJson(200, json.encodeToString(JsonObject.serializer(), resp))
            } catch (e: DateTimeParseException) {
                call.respondError(400, "静默时段格式须为 HH:mm")
            } catch (e: IllegalArgumentException) {
                call.respondError(400, e.message ?: "invalid_restraint_config")
            } catch (e: java.io.IOException) {
                call.respondError(500, "restraint_persist_failed")
            }
        }
    }
}

internal fun CloudAgentKernel.publicSilentPool(
    activeLoops: List<OpenLoopRecord> = orchestrationStore.openLoops
        .listLoops(OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES).filter { it.expiresAtMs > clockMs() },
): List<SilentDiscoveryNote> {
    val topics = activeLoops.filter { it.isPublicMainLoop() }.map { it.details.topicKey }.toSet()
    return proactiveEngine.restraintGate.listSilentDiscoveries(100)
        .filter { !it.isPrivate && (!it.topicKey.startsWith("openloop:") || it.topicKey in topics) }
}
