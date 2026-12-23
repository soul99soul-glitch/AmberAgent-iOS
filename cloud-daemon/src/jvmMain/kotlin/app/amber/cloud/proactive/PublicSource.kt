package app.amber.cloud.proactive

import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.factIdentity
import app.amber.cloud.security.CredentialRedactor
import kotlinx.serialization.Serializable
import java.net.URI
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset

/** Provenance belongs to the fetcher. A judge may select a row, never supply its metadata. */
@Serializable
data class PublicSource(
    val url: String,
    val publisher: String,
    val publishedAtMs: Long?,
    val fetchedAtMs: Long,
    val access: String,
    val snippet: String,
    val title: String = "",
    val text: String = "",
    val publishedDate: String? = null,
    val provider: String? = null,
)

internal fun publicationTime(raw: String?): Long? {
    if (raw == null) return null
    return runCatching { Instant.parse(raw).toEpochMilli() }.getOrNull()
        ?: runCatching { LocalDate.parse(raw).atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli() }.getOrNull()
}

private val link = Regex("""https?://[^\s<>()，。！？、）】]+""", RegexOption.IGNORE_CASE)
private val claimsFullAccess = Regex("""(?:读|看|通读|扫)(?:过|了|完){0,2}(?:这篇|所有|整篇|全部|其他|其它)?(?:原文|全文|推送|整篇)|read (?:the )?(?:full|entire)""", RegexOption.IGNORE_CASE)

internal fun PublicDeltaJudgmentDto.selectedSource(
    sources: List<PublicSource>, loop: OpenLoopRecord, spoken: String?,
): PublicSource? {
    val index = sourceIndex ?: if (sources.size == 1) 0 else return null
    val source = sources.getOrNull(index) ?: return null
    val uri = runCatching { URI(source.url) }.getOrNull() ?: return null
    if (uri.scheme !in setOf("https", "http") || uri.host == null || uri.userInfo != null ||
        CredentialRedactor.redact(source.url) != source.url) return null
    val output = listOfNotNull(title, summary, deliveryText, spoken, state).joinToString("\n")
    if (CredentialRedactor.redact(output) != output || link.findAll(output).any {
            HeartbeatDigOrchestrator.canonicalizeUrl(it.value.trimEnd('.', ',')) !=
                HeartbeatDigOrchestrator.canonicalizeUrl(source.url)
        }) return null
    if (source.access != "full_text" && claimsFullAccess.containsMatchIn(output)) return null
    if (loop.details.story != null || loop.details.intent == "news_followup") {
        // Date-only feeds have no time zone. Allow one day of precision loss.
        val published = source.publishedAtMs
        if (published != null && (published < loop.createdAtMs - 86_400_000L || published > source.fetchedAtMs + 86_400_000L)) return null
        if (deliveryMode == "none") return source
        val key = factIdentity(summary.ifBlank { deliveryText })
        if (key.isBlank() || loop.details.story?.knownFacts?.any { factIdentity(it) == key } == true) return null
    }
    return source
}
