package app.amber.cloud.orchestration

import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable

@Serializable
data class OpenLoopStory(
    val v: Int = 1,
    val subjectKey: String,
    val facet: String,
    val mode: String = "probe",
    val state: String = "",
    val knownFacts: List<String> = emptyList(),
    val lastSignalEventId: String? = null,
    val nextMilestoneAtMs: Long? = null,
    val promisedToWatch: Boolean = false,
    val origin: String = "cloud",
    val localDeviceId: String? = null,
    val localConversationId: String? = null,
    val localAnchorMessageId: String? = null,
) {
    internal fun withProgress(newState: String?, milestone: Long?, fact: String? = null) = copy(
        state = newState?.storyLine()?.ifBlank { state } ?: state,
        nextMilestoneAtMs = milestone,
        knownFacts = if (fact == null) knownFacts else compactFacts(knownFacts + fact),
    )
}

internal fun String.storyLine(limit: Int = 120) =
    CredentialRedactor.redact(trim()).replace(Regex("\\s+"), " ").take(limit)

internal fun compactFacts(facts: List<String>): List<String> =
    facts.map { it.storyLine() }.filter(String::isNotEmpty).asReversed()
        .distinctBy(::factIdentity).take(5).asReversed()

internal fun factIdentity(fact: String) = fact.lowercase().replace(Regex("""[\s，。！？、,!?]+"""), "")

internal fun OpenLoopRecord.followUpAt(now: Long, milestone: Long? = null): Long {
    val earliest = now + OpenLoopStore.LOW_COMPLETENESS_RETRY_GAP_MS
    if (milestone != null && milestone in (now + 1) until expiresAtMs) return milestone
    return when (details.story?.mode) {
        "probe" -> maxOf(earliest, createdAtMs + 144L * 3_600_000)
        "active", "explicit" -> now + 48L * 3_600_000
        else -> earliest
    }
}
