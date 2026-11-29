package app.amber.cloud.gateway

import app.amber.cloud.orchestration.DIALOGUE_CONTRACT_SCHEMA_VERSION
import app.amber.cloud.orchestration.DIALOGUE_FEATURE_REPLY_REF_V1
import app.amber.cloud.orchestration.DialogueConflict
import app.amber.cloud.orchestration.DialogueReplyRefInput
import app.amber.cloud.runtime.CloudAgentKernel
import io.ktor.http.*
import io.ktor.server.application.*
import io.ktor.server.request.*
import io.ktor.server.response.*
import io.ktor.server.routing.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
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
        val supported = setOf(DIALOGUE_FEATURE_REPLY_REF_V1)
        val negotiated = requestedDialogueFeatures().intersect(supported)
        if (negotiated.isNotEmpty()) {
            response.header("X-Amber-Dialogue-Features", negotiated.sorted().joinToString(","))
        }
        return negotiated
    }
    suspend fun ApplicationCall.error(code:Int,message:String)=respondText("{\"error\":\"$message\"}",ContentType.Application.Json,HttpStatusCode.fromValue(code))
    suspend fun ApplicationCall.device():PairedDevice? {
        val token=request.header(HttpHeaders.Authorization)?.takeIf {it.startsWith("Bearer ",true)}?.substringAfter(' ')
        return when(val auth=state.authenticateBearer(token)) {
            is CloudGatewayState.AuthResult.Authenticated->auth.device
            else->{error(401,"unauthorized");null}
        }
    }
    suspend fun ApplicationCall.submit(kind:String) {
        val device=device()?:return
        negotiateDialogueFeatures()
        try {
            val text=receiveText();require(text.length<=100_000)
            val body=json.decodeFromString<DialogueRequest>(text)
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
                legacyClient = isLegacyClient(),
            )
            respondText(json.encodeToString(receipt),ContentType.Application.Json,
                if(kind=="stop"||receipt.replayed||receipt.state=="cancelled")HttpStatusCode.OK else HttpStatusCode.Accepted)
        }catch(e:DialogueConflict){error(409,e.code)}
        catch(_:NoSuchElementException){error(404,"task_not_found")}
        catch(e:IllegalArgumentException){
            when (e.message) {
                "task_terminal" -> error(409, "task_terminal")
                "reply_target_unavailable" -> error(400, "reply_target_unavailable")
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
            val receipt = kernel.nativeDialogue.receipt(device, call.parameters["requestId"].orEmpty(), legacyClient = call.isLegacyClient())
                ?: return@get call.error(404, "receipt_not_found")
            call.respondText(json.encodeToString(receipt),ContentType.Application.Json)
        }
        get("/v2/dialogue/events"){
            call.device()?:return@get
            val negotiated = call.negotiateDialogueFeatures()
            val supportsReplyRef = DIALOGUE_FEATURE_REPLY_REF_V1 in negotiated
            try {
                val after=call.request.queryParameters["after"]?.toLong()?:0
                val limit=call.request.queryParameters["limit"]?.toInt()?:100
                val conversationId=call.request.queryParameters["conversationId"]?.trim()?.takeIf { it.isNotEmpty() }
                val page = kernel.orchestrationStore.dialogue.page(
                    after = after,
                    limit = limit,
                    legacyClient = call.isLegacyClient(),
                    conversationId = conversationId,
                    viewerIsOwner = true,
                    supportsReplyRef = supportsReplyRef,
                ).copy(soulRevision = kernel.soulStore.currentRevision())
                val pageObject = json.encodeToJsonElement(app.amber.cloud.orchestration.DialoguePage.serializer(), page).jsonObject
                val payload = JsonObject(pageObject + ("memoryRev" to JsonPrimitive(kernel.memoryStore.currentMemoryRev())))
                call.respondText(json.encodeToString(JsonObject.serializer(), payload), ContentType.Application.Json)
            }catch(_:IllegalArgumentException){call.error(400,"invalid_cursor")}
        }
    }
}
