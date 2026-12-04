package app.amber.feature.modelcouncil

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import app.amber.ai.core.ReasoningLevel
import kotlin.uuid.Uuid

const val DEFAULT_MODEL_COUNCIL_MAX_SEATS = 8
const val DEFAULT_MODEL_COUNCIL_DEFAULT_ROUNDS = 2
const val DEFAULT_MODEL_COUNCIL_MAX_ROUNDS = 5
const val DEFAULT_MODEL_COUNCIL_SEAT_TIMEOUT_MS = 180_000L
const val DEFAULT_MODEL_COUNCIL_TOTAL_TIMEOUT_MS = 8 * 60_000L
const val DEFAULT_MODEL_COUNCIL_OUTPUT_BUDGET_CHARS = 12_000
const val DEFAULT_MODEL_COUNCIL_WAIT_TIMEOUT_MS = 180_000L
const val EXTENDED_MODEL_COUNCIL_SEAT_TIMEOUT_MS = 20 * 60_000L
const val EXTENDED_MODEL_COUNCIL_TOTAL_TIMEOUT_MS = 45 * 60_000L
const val EXTENDED_MODEL_COUNCIL_OUTPUT_BUDGET_CHARS = 200_000
const val MODEL_COUNCIL_EXTERNAL_MODEL_PLACEHOLDER = "00000000-0000-0000-0000-000000000000"

@Serializable
data class ModelCouncilRuntimeSetting(
    val enabled: Boolean = false,
    val defaultSeats: List<ModelCouncilSeat> = emptyList(),
    val synthesisModelId: Uuid? = null,
    val maxSeats: Int = DEFAULT_MODEL_COUNCIL_MAX_SEATS,
    val defaultRounds: Int = DEFAULT_MODEL_COUNCIL_DEFAULT_ROUNDS,
    val maxRounds: Int = DEFAULT_MODEL_COUNCIL_MAX_ROUNDS,
    val seatTimeoutMs: Long = DEFAULT_MODEL_COUNCIL_SEAT_TIMEOUT_MS,
    val totalTimeoutMs: Long = DEFAULT_MODEL_COUNCIL_TOTAL_TIMEOUT_MS,
    val outputBudgetChars: Int = DEFAULT_MODEL_COUNCIL_OUTPUT_BUDGET_CHARS,
    val showSeatOutputs: Boolean = false,
)

@Serializable
data class ModelCouncilSeat(
    @SerialName("seat_id")
    val seatId: String,
    val name: String,
    val role: String,
    @SerialName("model_id")
    val modelId: Uuid,
    @SerialName("runner_type")
    val runnerType: ModelCouncilSeatRunner = ModelCouncilSeatRunner.PROVIDER_MODEL,
    @SerialName("system_prompt")
    val systemPrompt: String = "",
    @SerialName("output_budget_chars")
    val outputBudgetChars: Int = DEFAULT_MODEL_COUNCIL_OUTPUT_BUDGET_CHARS,
    @SerialName("reasoning_level")
    val reasoningLevel: ReasoningLevel? = null,
    val temperature: Float? = null,
    @SerialName("external_tool")
    val externalTool: String = "",
    @SerialName("external_runtime")
    val externalRuntime: String = "",
    @SerialName("external_model")
    val externalModel: String = "",
)

@Serializable
enum class ModelCouncilSeatRunner {
    @SerialName("provider_model")
    PROVIDER_MODEL,

    @SerialName("external_cli")
    EXTERNAL_CLI,
}
