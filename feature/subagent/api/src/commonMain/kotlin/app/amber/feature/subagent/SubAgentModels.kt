package app.amber.feature.subagent

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import app.amber.ai.core.ReasoningLevel
import kotlin.uuid.Uuid

const val DEFAULT_SUB_AGENT_MAX_CONCURRENT_RUNS = 2
const val DEFAULT_SUB_AGENT_TIMEOUT_MS = 5 * 60_000L
const val DEFAULT_SUB_AGENT_MAX_TURNS = 4
const val DEFAULT_SUB_AGENT_OUTPUT_BUDGET_CHARS = 12_000
const val EXTENDED_SUB_AGENT_TIMEOUT_MS = 20 * 60_000L
const val EXTENDED_SUB_AGENT_OUTPUT_BUDGET_CHARS = 200_000

@Serializable
data class SubAgentPoolModel(
    val modelId: Uuid,
    val reasoningLevel: ReasoningLevel? = null,
)

@Serializable
data class SubAgentRuntimeSetting(
    val enabled: Boolean = false,
    val mode: SubAgentMode = SubAgentMode.ROSTER,
    val allowDynamicSubAgents: Boolean = true,
    val maxConcurrentRuns: Int = DEFAULT_SUB_AGENT_MAX_CONCURRENT_RUNS,
    val timeoutMs: Long = DEFAULT_SUB_AGENT_TIMEOUT_MS,
    val modelPool: List<SubAgentPoolModel> = emptyList(),
    val maxTurns: Int = DEFAULT_SUB_AGENT_MAX_TURNS,
    val outputBudgetChars: Int = DEFAULT_SUB_AGENT_OUTPUT_BUDGET_CHARS,
    val overrides: Map<String, SubAgentOverride> = emptyMap(),
    val customDefinitions: List<SubAgentDefinition> = emptyList(),
)

@Serializable
enum class SubAgentMode {
    @SerialName("roster")
    ROSTER,

    @SerialName("smart_dynamic")
    SMART_DYNAMIC,
}

@Serializable
data class SubAgentOverride(
    val systemPrompt: String? = null,
    val modelId: Uuid? = null,
    val temperature: Float? = null,
    val reasoningLevel: ReasoningLevel? = null,
    val maxTurnsOverride: Int? = null,
    val timeoutMsOverride: Long? = null,
    val outputBudgetOverride: Int? = null,
    val toolAllowlist: Set<String>? = null,
    val defaultSkillNames: List<String>? = null,
)

@Serializable
data class SubAgentDefinition(
    val id: String,
    val name: String,
    val description: String,
    val systemPrompt: String,
    val toolAllowlist: Set<String>,
    val maxTurns: Int = DEFAULT_SUB_AGENT_MAX_TURNS,
    val timeoutMs: Long = DEFAULT_SUB_AGENT_TIMEOUT_MS,
    val outputBudgetChars: Int = DEFAULT_SUB_AGENT_OUTPUT_BUDGET_CHARS,
    val dynamic: Boolean = false,
    val modelId: Uuid? = null,
    val temperature: Float? = null,
    val reasoningLevel: ReasoningLevel? = null,
    val routingHint: String = "",
    val supportsModelOverride: Boolean = true,
    val phaseLabels: List<String> = emptyList(),
)
