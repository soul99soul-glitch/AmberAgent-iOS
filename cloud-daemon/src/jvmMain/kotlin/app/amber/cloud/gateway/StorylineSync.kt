package app.amber.cloud.gateway

import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.OpenLoopStore
import app.amber.cloud.orchestration.OpenLoopStory
import app.amber.cloud.orchestration.OrchestrationHash
import app.amber.cloud.orchestration.PendingLoopEvidence
import app.amber.cloud.proactive.SilentDiscoveryNote
import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

/** Allow-list the public card. Never copy the request, a preview or a local utterance into a loop. */
internal fun OpenLoopStore.uploadStory(body: JsonObject, deviceId: String, nowMs: Long): OpenLoopRecord? {
    fun field(name: String, max: Int): String = publicText(body[name], max)
    val facts = body["knownFacts"] as? JsonArray ?: throw IllegalArgumentException()
    require(facts.size <= 5)
    val milestone = body["nextMilestoneAtMs"]?.takeUnless { it is JsonNull }?.let {
        require(it is JsonPrimitive && !it.isString)
        requireNotNull(it.longOrNull?.takeIf { value -> value > 0 })
    }
    val mode = field("mode", 8)
    require(mode in setOf("observe", "probe", "active", "explicit"))
    val story = OpenLoopStory(
        subjectKey = field("subjectKey", 120),
        facet = field("facet", 120),
        mode = mode,
        knownFacts = facts.map { publicText(it, OpenLoopStore.MAX_SUMMARY_CHARS) },
        nextMilestoneAtMs = milestone,
        origin = "local",
        localDeviceId = deviceId,
        localConversationId = field("localConversationId", 128),
        localAnchorMessageId = field("localAnchorMessageId", 128),
    )
    val key = listOf(deviceId, story.localConversationId, story.localAnchorMessageId).joinToString("\n")
    val anchor = "local_story:" + OrchestrationHash.sha256Hex(key)
    return createOrUpdateLatentLoop(
        ownerId = deviceId,
        conversationId = PRIMARY_CONVERSATION_ID.toString(),
        originLedgerId = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
        anchorEventId = anchor,
        anchorPreview = "",
        questionSummary = field("questionSummary", OpenLoopStore.MAX_SUMMARY_CHARS),
        answerSummary = story.knownFacts.lastOrNull().orEmpty(),
        intent = OpenLoopStore.INTENT_NEWS_FOLLOWUP,
        completeness = 10,
        stakes = 2,
        searchQuery = field("searchQuery", 240),
        nowMs = nowMs,
        story = story,
    )
}

private fun publicText(value: JsonElement?, max: Int): String {
    require(value is JsonPrimitive && value.isString)
    val text = value.content.trim()
    require(text.length in 1..max && text.none(Char::isISOControl) && CredentialRedactor.redact(text) == text)
    return text
}

@Serializable
data class StorylineDto(
    val id: String,
    val topicKey: String,
    val subjectKey: String,
    val facet: String,
    val mode: String,
    val state: String,
    val status: String,
    val nextCheckAtMs: Long? = null,
    val expiresAtMs: Long,
    val promisedToWatch: Boolean,
    val origin: String,
    val canManage: Boolean,
    val questionSummary: String? = null,
    val searchQuery: String? = null,
    val knownFacts: List<String>? = null,
    val nextMilestoneAtMs: Long? = null,
    val localDeviceId: String? = null,
    val localConversationId: String? = null,
    val localAnchorMessageId: String? = null,
)

internal fun OpenLoopRecord.isPublicMainLoop(): Boolean =
    kind == OpenLoopRecord.KIND_LATENT && sourceKind == OpenLoopRecord.SOURCE_PUBLIC &&
        conversationId == PRIMARY_CONVERSATION_ID.toString() && authRef == null

internal fun OpenLoopRecord.storyline(deviceId: String, compact: Boolean = false): StorylineDto? {
    val story = details.story ?: return null
    if (!isPublicMainLoop()) return null
    return StorylineDto(
        id = id,
        topicKey = details.topicKey,
        subjectKey = story.subjectKey,
        facet = story.facet,
        mode = story.mode,
        state = story.state,
        status = status,
        nextCheckAtMs = nextCheckAtMs,
        expiresAtMs = expiresAtMs,
        promisedToWatch = story.promisedToWatch,
        origin = story.origin,
        canManage = ownerId == deviceId,
        questionSummary = details.questionSummary.takeUnless { compact },
        searchQuery = details.searchQuery.takeUnless { compact },
        knownFacts = story.knownFacts.takeUnless { compact },
        nextMilestoneAtMs = story.nextMilestoneAtMs.takeUnless { compact },
        localDeviceId = story.localDeviceId.takeUnless { compact },
        localConversationId = story.localConversationId.takeUnless { compact },
        localAnchorMessageId = story.localAnchorMessageId.takeUnless { compact },
    )
}

@Serializable
internal data class DeliveredFactDto(
    val storylineId: String,
    val subjectKey: String,
    val facet: String,
    val eventId: String,
    val summary: String,
    val sourceLabel: String,
    val sourceUrl: String? = null,
    val publishedAtMs: Long? = null,
    val fetchedAtMs: Long? = null,
    val access: String? = null,
)

internal fun PendingLoopEvidence.deliveredFact(loop: OpenLoopRecord?): DeliveredFactDto? {
    val story = loop?.details?.story ?: return null
    if (!loop.isPublicMainLoop() || loop.status in setOf(OpenLoopRecord.STATUS_REVOKED, OpenLoopRecord.STATUS_MUTED) ||
        payload.isPrivate || conversationId != loop.conversationId
    ) return null
    return DeliveredFactDto(
        storylineId = loopId,
        subjectKey = story.subjectKey,
        facet = story.facet,
        eventId = payload.adoptedByEventId ?: "proactive:${payload.signalId}",
        summary = payload.summary,
        sourceLabel = payload.sourceLabel,
        sourceUrl = payload.sourceUrl,
        publishedAtMs = payload.publishedAtMs,
        fetchedAtMs = payload.fetchedAtMs,
        access = payload.access,
    )
}

@Serializable
internal data class StorylineSyncDto(
    val storylines: List<StorylineDto>,
    val deliveredFacts: List<DeliveredFactDto>,
    val silentNotes: List<SilentDiscoveryNote>,
)
