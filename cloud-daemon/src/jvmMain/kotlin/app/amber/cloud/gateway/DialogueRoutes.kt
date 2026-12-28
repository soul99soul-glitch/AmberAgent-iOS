package app.amber.cloud.gateway

import app.amber.cloud.orchestration.DIALOGUE_CONTRACT_SCHEMA_VERSION
import app.amber.cloud.orchestration.DIALOGUE_FEATURE_ATTACHMENTS_V1
import app.amber.cloud.orchestration.DIALOGUE_FEATURE_REACTION_V1
import app.amber.cloud.orchestration.DIALOGUE_FEATURE_REPLY_REF_V1
import app.amber.cloud.orchestration.VOICE_MESSAGE_VERSION
import app.amber.cloud.orchestration.DialogueAttachmentInput
import app.amber.cloud.orchestration.DialogueConflict
import app.amber.cloud.orchestration.DialogueReactionConflict
import app.amber.cloud.orchestration.DialogueReactionRequest
import app.amber.cloud.orchestration.DialogueReactionResult
import app.amber.cloud.orchestration.DialogueReplyRefInput
import app.amber.cloud.proactive.readBoundedBody
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventStore.NoteView
import app.amber.cloud.orchestration.isPublicNote
import io.ktor.http.*
import io.ktor.server.application.*
import io.ktor.server.request.*
import io.ktor.server.response.*
import io.ktor.server.routing.*
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject

@Serializable private data class DialogueRequest(
    val requestId: String,
    val text: String = "",
    val conversationId: String? = null,
    val executorKind: String? = null,
    val executorId: String? = null,
    val epoch: Long? = null,
    val parentRunId: String? = null,
    val observedSeq: Long? = null,
    val ledgerId: String? = null,
    val replyTo: DialogueReplyRefInput? = null,
    val attachments: List<DialogueAttachmentInput>? = null,
)
internal fun Application.configureDialogueRoutes(state:CloudGatewayState,kernel:CloudAgentKernel) {
    val json=Json {encodeDefaults=true; ignoreUnknownKeys=true}
    fun ApplicationCall.isLegacyClient() =
        request.header("X-Amber-Dialogue-Version") != DIALOGUE_CONTRACT_SCHEMA_VERSION.toString()
    fun ApplicationCall.requestedDialogueFeatures(): Set<String> =
        request.header("X-Amber-Dialogue-Features")
            ?.split(',')
            ?.map { it.trim().lowercase() }
            ?.filter { it.isNotEmpty() }
            ?.toSet()
            .orEmpty()
    fun ApplicationCall.negotiateDialogueFeatures(): Set<String> {
        val supported = setOf(DIALOGUE_FEATURE_REPLY_REF_V1, DIALOGUE_FEATURE_REACTION_V1, DIALOGUE_FEATURE_ATTACHMENTS_V1, VOICE_MESSAGE_VERSION)
        val features = if (state.collabDeliveryEnabled) supported + COLLAB_DELIVERY else supported
        val negotiated = if (isLegacyClient()) emptySet() else requestedDialogueFeatures().intersect(features)
        if (negotiated.isNotEmpty()) {
            response.header("X-Amber-Dialogue-Features", negotiated.sorted().joinToString(","))
        }
        return negotiated
    }
    suspend fun ApplicationCall.error(code: Int, message: String) = respondGatewayError(code, message)
    suspend fun ApplicationCall.device(): PairedDevice? =
        authenticateGatewayDevice(state, corruptedMessage = "device_store_unavailable")
    suspend fun ApplicationCall.submit(kind:String) {
        val device=device()?:return
        val negotiated = negotiateDialogueFeatures()
        try {
            val allowAttachments = kind != "stop" && DIALOGUE_FEATURE_ATTACHMENTS_V1 in negotiated
            val maxBodyBytes = if (allowAttachments) RelayStore.MAX_HTTP_BODY_BYTES else 100_000
            val rawBytes = receiveChannel().readBoundedBody(maxBodyBytes)
                ?: return error(413, "payload_too_large")
            val text = rawBytes.decodeToString(throwOnInvalidSequence = true)
            val body=json.decodeFromString<DialogueRequest>(text)
            val fields = json.parseToJsonElement(text).jsonObject
            if (fields["scope"]?.let { it != JsonPrimitive("chat") } == true ||
                fields["messageKind"]?.let { it != JsonPrimitive("user_direct") } == true) {
                return error(400, "invalid_dialogue_source")
            }
            val attachmentsInput = body.attachments?.takeIf { it.isNotEmpty() }
            if (attachmentsInput != null && kind == "stop") {
                return error(400, "invalid_request")
            }
            if (attachmentsInput != null && !allowAttachments) {
                return error(400, "attachments_not_supported")
            }
            if (attachmentsInput == null && rawBytes.size > 100_000) {
                return error(413, "payload_too_large")
            }
            val receipt=kernel.nativeDialogue.submit(
                device = device,
                requestId = body.requestId,
                text = body.text,
                kind = kind,
                workItemId = parameters["id"],
                conversationId = body.conversationId,
                executorKind = body.executorKind,
                executorId = body.executorId,
                epoch = body.epoch,
                parentRunId = body.parentRunId,
                observedSeq = body.observedSeq,
                ledgerId = body.ledgerId,
                replyToRef = body.replyTo,
                attachments = attachmentsInput,
                legacyClient = isLegacyClient(),
                collabDelivery = COLLAB_DELIVERY in negotiated,
            )
            respondText(json.encodeToString(receipt),ContentType.Application.Json,
                if(kind=="stop"||receipt.replayed||receipt.state=="cancelled")HttpStatusCode.OK else HttpStatusCode.Accepted)
        }catch(e:CancellationException){throw e}
        catch(e:DialogueConflict){error(409,e.code)}
        catch(_:NoSuchElementException){error(404,"task_not_found")}
        catch(_:java.nio.charset.CharacterCodingException){error(400,"invalid_request")}
        catch(e:IllegalArgumentException){
            when (e.message) {
                "task_terminal" -> error(409, "task_terminal")
                "reply_target_unavailable" -> error(400, "reply_target_unavailable")
                "attachment_relay_not_found" -> error(400, "attachment_relay_not_found")
                "attachment_too_large" -> error(413, "attachment_too_large")
                "invalid_attachment" -> error(400, "invalid_attachment")
                else -> error(400, "invalid_request")
            }
        }
    }
    routing {
        post("/v2/dialogue/messages"){call.submit("message")}
        post("/v2/work-items/{id}/inputs"){call.submit("followup")}
        post("/v2/work-items/{id}/stop"){call.submit("stop")}
        get("/v2/dialogue/receipts/{requestId}"){
            val device=call.device()?:return@get
            call.negotiateDialogueFeatures()
            val receipt = kernel.nativeDialogue.receipt(device, call.parameters["requestId"].orEmpty(), legacyClient = call.isLegacyClient())
                ?: return@get call.error(404, "receipt_not_found")
            call.respondText(json.encodeToString(receipt),ContentType.Application.Json)
        }
        put("/v2/dialogue/messages/{eventId}/reaction") {
            val device = call.device() ?: return@put
            call.negotiateDialogueFeatures()
            val eventId = call.parameters["eventId"].orEmpty()
            try {
                val text = call.receiveText()
                require(text.length <= 16_384)
                val body = json.decodeFromString<DialogueReactionRequest>(text)
                val result = kernel.putUserMessageReaction(device = device, eventId = eventId, request = body)
                call.respondText(json.encodeToString(result), ContentType.Application.Json, HttpStatusCode.OK)
            } catch (e: DialogueReactionConflict) {
                val payload = buildJsonObject {
                    put("error", JsonPrimitive("reaction_conflict"))
                    put("current", json.encodeToJsonElement(DialogueReactionResult.serializer(), e.current))
                }
                call.respondText(json.encodeToString(JsonObject.serializer(), payload), ContentType.Application.Json, HttpStatusCode.Conflict)
            } catch (e: DialogueConflict) {
                call.error(409, e.code)
            } catch (_: NoSuchElementException) {
                call.error(404, "reaction_target_not_found")
            } catch (e: IllegalArgumentException) {
                val code = when (e.message) {
                    "invalid_reaction_emoji", "reaction_target_unavailable",
                    "invalid_event_id", "invalid_conversation_id",
                    "invalid_origin_ledger_id", "invalid_request_id", "invalid_base_seq" -> e.message!!
                    else -> "invalid_request"
                }
                call.error(400, code)
            }
        }
        get("/v2/dialogue/events"){
            val device=call.device()?:return@get
            val negotiated = call.negotiateDialogueFeatures()
            val supportsReplyRef = DIALOGUE_FEATURE_REPLY_REF_V1 in negotiated
            val supportsReaction = DIALOGUE_FEATURE_REACTION_V1 in negotiated
            val supportsAttachments = DIALOGUE_FEATURE_ATTACHMENTS_V1 in negotiated
            try {
                val after=call.request.queryParameters["after"]?.toLong()?:0
                val limit=call.request.queryParameters["limit"]?.toInt()?:100
                val conversationId=call.request.queryParameters["conversationId"]?.trim()?.takeIf { it.isNotEmpty() }
                val page = kernel.orchestrationStore.dialogue.page(
                    after = after,
                    limit = limit,
                    legacyClient = call.isLegacyClient(),
                    conversationId = conversationId,
                    viewerDeviceId = device.id,
                    supportsReplyRef = supportsReplyRef,
                    supportsReaction = supportsReaction,
                    supportsAttachments = supportsAttachments,
                ).copy(soulRevision = kernel.soulStore.currentRevision())
                val pageObject = json.encodeToJsonElement(app.amber.cloud.orchestration.DialoguePage.serializer(), page).jsonObject
                val dismissedIds = kernel.orchestrationStore.dialogue.listDismissedProactiveSignalIds()
                // Restoring exposes the old event on the notes projection only. It neither advances
                // the dialogue cursor nor appends a second event or push notification.
                val notes = if (conversationId == PRIMARY_CONVERSATION_ID.toString() && !call.isLegacyClient()) {
                    kernel.noteProjection()
                } else emptyMap()
                val wantsCollab = !call.isLegacyClient() && COLLAB_DELIVERY in call.requestedDialogueFeatures()
                val items = if (!wantsCollab) pageObject.getValue("items") else JsonArray(page.items.map { event ->
                    val item = json.encodeToJsonElement(DialogueEvent.serializer(), event).jsonObject
                    state.macMergeStore.reports.decorateDialogue(item, device.id)
                })
                val payload = JsonObject(
                    pageObject + ("items" to items) + notes +
                        ("memoryRev" to JsonPrimitive(kernel.memoryStore.currentMemoryRev())) +
                        ("dismissedProactiveSignalIds" to JsonArray(dismissedIds.map(::JsonPrimitive)))
                )
                call.respondText(json.encodeToString(JsonObject.serializer(), payload), ContentType.Application.Json)
            }catch(_:IllegalArgumentException){call.error(400,"invalid_cursor")}
        }
    }
}

private fun CloudAgentKernel.noteProjection(): Map<String, JsonElement> {
    val store = orchestrationStore.dialogue
    val views = store.noteViews()
    // Recent edits must not evict the existing restoration window.
    val recent = (views.keys.take(100) + views.filterValues { it.restored }.keys.take(100)).distinct()
    if (recent.isEmpty()) return emptyMap()
    val visible = mutableMapOf<String, JsonObject>()
    val silent by lazy { publicSilentPool().map { it.signalId }.toSet() }
    val ids = mutableListOf<JsonPrimitive>()
    val restored = mutableListOf<JsonElement>()
    for (id in recent - store.dismissedSignalsIn(recent)) {
        val view = views.getValue(id)
        val event = store.findEvent("proactive:$id")
        if (event == null) {
            if (id !in silent) continue
        } else if (!event.isPublicNote() || event.proactive?.signalId != id) continue
        visible[id] = gatewayJson.encodeToJsonElement(NoteView.serializer(), view).jsonObject
        if (view.restored && event != null) {
            val meta = requireNotNull(event.proactive)
            val safe = DialogueEvent(
                id = event.id, kind = event.kind, role = event.role, text = view.body ?: event.text,
                seq = event.seq, topicId = event.topicId, conversationId = event.conversationId,
                originLedgerId = event.originLedgerId, ledgerId = event.ledgerId,
                proactive = meta.copy(title = view.title ?: meta.title, checkPrompt = null), createdAtMs = event.createdAtMs,
            )
            restored += gatewayJson.encodeToJsonElement(DialogueEvent.serializer(), safe)
        }
        if (view.restored) ids += JsonPrimitive(id)
    }
    return buildMap {
        put("noteViews", JsonObject(visible))
        if (ids.isNotEmpty()) {
            put("restoredProactiveSignalIds", JsonArray(ids))
            put("restoredProactiveEvents", JsonArray(restored))
        }
    }
}
