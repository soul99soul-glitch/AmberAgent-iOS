package app.amber.feature.live

import kotlinx.serialization.Serializable

@Serializable
data class LiveModeSetting(
    val enabled: Boolean = false,
    val autoRefresh: Boolean = true,
    val refreshIntervalMs: Long = 1_500L,
    val stableDelayMs: Long = 1_500L,
    val minAnalysisIntervalMs: Long = 10_000L,
    val maxNodes: Int = 180,
    val voiceInputEnabled: Boolean = true,
)
