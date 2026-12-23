package app.amber.cloud.orchestration

/** Count only a visible fact, including speech. Sharing a topic or source is insufficient. */
internal fun DialogueEvent.mentionsHeldFact(summary: String): Boolean {
    val fact = factIdentity(summary)
    if (fact.isBlank()) return false
    val voice = voiceMessage
    return (voice?.pureVoice != true && fact in factIdentity(text)) ||
        (voice != null && fact in factIdentity(voice.transcript))
}
